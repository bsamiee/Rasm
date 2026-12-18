using System.Numerics;
using Rasm.UI.Accessibility;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Values;
using Rasm.UI.Input;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Media;
using Rasm.UI.Parts;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;
using SkiaSharp;

namespace Rasm.UI.Controls;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ImageView(Content<ImageSource> Source) : View.Component {
    public Option<Bound<PlotPlane>> View { get; init; }
    public Option<string> Caption { get; init; }
    public Seq<View> Overlays { get; init; }
    public Seq<ImageMark> Marks { get; init; }
    public Option<Loupe> Loupe { get; init; }
    public Option<ColorRamp> Scale { get; init; }
    public ImageRules Rules { get; init; } = new() { Rendering = ImageRendering.Pixelated };
    public Seq<(UnitPoint At, UnitPoint Align, View Content)> Labels { get; init; }
    public Option<Func<Option<UnitPoint>, IO<Unit>>> Hovered { get; init; }

    public Option<PlotPlane> Fit => Source.Current.Bind(static source => Framed(source.Info.Rect));

    public Option<float> Zoom(float across)
        => (View.Bind(static bound => bound.Value) || Fit).Bind(static view => view.Dimension(PhysicalAxis.Horizontal)).Map(axis => across / float.Abs(axis.Domain.Span));

    // --- [DRAWING]

    public override View Drawn(Context context)
        => Source.Drawn(source => Framed(source.Info.Rect).Match(Some: fit => Placed(fit, source), None: () => new Layers())) with {
            Spoken = Accessible.Derived with { Role = AccessRole.Image, Label = Caption, Help = Source.Message },
        };

    private Layers Placed(PlotPlane fit, ImageSource source) {
        Vector2 extent = new(source.Info.Width, source.Info.Height);
        ImageRules rules = Rules with { Scale = Scale || Rules.Scale };
        View pictured = new Image(source) { Rules = rules };
        Pinned Covered(View view) => new(Vector2.Zero, view) { Span = extent };
        return new(
            new Plotted(View.Bind(static bound => bound.Value).IfNone(fit), Seq(Covered(pictured))
                + Overlays.Map(Covered)
                + Marks.Map(mark => Covered(mark.Drawn(extent, rules)))
                + Loupe.Map(loupe => {
                    UnitRect frame = loupe.Frame.IfNone(loupe.Lens);
                    return new Pinned(frame.Low.Vector * extent, loupe.Drawn(pictured)) { Span = (frame.High.Vector - frame.Low.Vector) * extent };
                }).ToSeq()
                + Labels.Map(label => new Pinned(label.At.Vector * extent, label.Content) { Align = label.Align })) {
                Style = Look.None with { States = Source.States },
                Behavior = Behavior.None with { Part = View.Map(bound => (Part)new Part.Navigate(bound with { Default = bound.Default || Some(fit) }) { Natural = Vector2.One }) },
                BoxSizing = BoxSizing.Content with { Width = Sizing.Fill, Aspect = Factor.Validated(extent.X / extent.Y).ToOption() },
                Hovered = Hovered.Map<Func<Option<Vector2>, IO<Unit>>>(report => at => report(at.Bind(point =>
                    (Fraction.Validated(point.X / extent.X), Fraction.Validated(point.Y / extent.Y)).Apply(static (across, down) => new UnitPoint(across, down)).As().ToOption()))),
            },
            new Flex(PhysicalAxis.Vertical, Caption.Map(static caption => (View)new Text(caption) { Style = new(StyleRole.OverlayCaption) })
                .ToSeq()) { Align = UnitPoint.Bottom }.Grown());
    }

    private static Option<PlotPlane> Framed(SKRect pixels)
        => (AxisRange.Validated(pixels.Left, pixels.Right), AxisRange.Validated(pixels.Bottom, pixels.Top))
            .Apply(static (across, down) => (PlotPlane)new PlotPlane.Cartesian(new Axis.Linear(across), new Axis.Linear(down))).As().ToOption();
}

public closed record ImageMark {
    private static readonly PlotPlane.Cartesian s_unit = new(new Axis.Linear(AxisRange.Unit), new Axis.Linear(new AxisRange(1f, 0f)));
    private static readonly Grips<Fraction> s_split = Grips.Fixed(Lens<Fraction, Vector2>.New(static at => new Vector2(at, 0.5f), static to => _ => Fraction.Clamped(to.X)));

    public sealed record Point(Bound<UnitPoint> Value) : ImageMark;

    public sealed record Line(Bound<UnitLine> Value) : ImageMark {
        public Option<Func<Vector2, View>> Measure { get; init; }
    }

    public sealed record Region(Bound<UnitRect> Value) : ImageMark {
        public Option<Factor> Aspect { get; init; }
    }

    public sealed record Compare(Content<ImageSource> Before, Bound<Fraction> At) : ImageMark;

    internal View Drawn(Vector2 extent, ImageRules rules)
        => this switch {
            Point point => new Part.Drag<UnitPoint>(point.Value, Grips.Point) { Ground = CursorShape.Crosshair }.Drawn(s_unit),
            Line line => new Part.Drag<UnitLine>(line.Value, Grips.Line).Drawn(s_unit,
                line.Value.Value.Map(held => {
                    Vector2 start = held.From.Vector;
                    Vector2 end = held.To.Vector;
                    View path = new View.Mark(new Figure.Path([start, end])) { Style = new(StyleRole.Needle) };
                    return line.Measure.Map(measure => new View.Plotted(s_unit,
                        new Pinned(s_unit.Center, path),
                        new Pinned(Vector2.Lerp(start, end, (float)Fraction.Half), measure((end - start) * extent)) { Align = UnitPoint.Center }).Grown())
                        .IfNone(path);
                }).ToSeq()),
            Region region => new Part.Drag<UnitRect>(region.Value,
                Grips.Rect(region.Aspect.Bind(wide => extent.X > 0f ? Factor.Validated((float)wide * extent.Y / extent.X).ToOption() : None))).Drawn(s_unit,
                region.Value.Value.Bind(static held => Figure.Region.Spanning(held.Low.X, held.High.X, held.Low.Y, held.High.Y))
                    .Map(static figure => (View)new View.Mark(figure) { Style = new(StyleRole.Ring) }).ToSeq()),
            Compare compare => new View.Layers(
                new View.Plotted(s_unit, (from source in compare.Before.Current
                                          from at in compare.At.Value
                                          from across in AxisRange.Validated(0f, at).ToOption()
                                          select new Pinned(Vector2.Zero, new View.Plotted(new PlotPlane.Cartesian(new Axis.Linear(across), s_unit.Y),
                                              new Pinned(Vector2.Zero, new View.Image(source) { Rules = rules }) { Span = Vector2.One }).Grown()) {
                                              Span = new Vector2(at, 1f),
                                          }).ToSeq()).Grown(),
                new Part.Drag<Fraction>(compare.At, s_split).Drawn(s_unit,
                    compare.At.Value.Map(static at => (View)new View.Mark(new Figure.Path([new Vector2(at, 0f), new Vector2(at, 1f)])) { Style = new(StyleRole.Needle) }).ToSeq())),
        };
}

public sealed record Loupe(UnitRect Lens, Filter.Magnify Magnify) {
    public Option<UnitRect> Frame { get; init; }

    internal View Drawn(View image)
        => (from across in AxisRange.Validated(Lens.Low.X, Lens.High.X).ToOption()
            from down in AxisRange.Validated(Lens.High.Y, Lens.Low.Y).ToOption()
            select new View.Plotted(new PlotPlane.Cartesian(new Axis.Linear(across), new Axis.Linear(down)), new Pinned(Vector2.Zero, image) { Span = Vector2.One }) {
                Style = new(StyleRole.Ring) { Rules = new([(StyleRole.Ring, ViewStyle.Empty with { Clip = Clipping.Content, Filters = Seq<Filter>(Magnify) })]) },
            }.Grown()).IfNone(() => new View.Layers());
}

public sealed record LivePicture(ItemPicture.Live Picture) : View.Component {
    internal Option<Fin<ImageSource>> Shown { get; init; }
    public ImageRules Rules { get; init; } = new() { Fit = ImageFit.Cover };
    public Option<Func<Content<ImageSource>, View>> Presentation { get; init; }

    public override View Drawn(Context context)
        => Presentation.Map(draw => draw(Shown.Map(Content.Arrived).IfNone(static () => new Content<ImageSource>.Pending())))
            .IfNone(() => Shown.Match(
            Some: shown => shown.Match(
                Succ: source => new Layers(Well([]), new Image(source) { Rules = Rules }.Grown()),
                Fail: static reason => Well([StyleState.Refused]) with { Behavior = Behavior.None with { Help = Some<View>(new Text(reason.Message) { Role = TypeRole.Note }) } }),
            None: static () => Well([])));

    internal static View Pictured(ItemPicture picture, Func<ItemPicture.Live, Option<Fin<ImageSource>>> pictures)
        => picture switch {
            ItemPicture.Still still => Covered(still.Source),
            ItemPicture.Drawn drawn => drawn.View,
            ItemPicture.Live live => new LivePicture(live) { Shown = pictures(live) },
        };

    private static Image Covered(ImageSource source) => new(source) { Rules = new ImageRules { Fit = ImageFit.Cover } };

    private static View Well(HashSet<StyleState> states) => new Layers { Style = new(StyleRole.Well) { States = states } }.Grown();
}
