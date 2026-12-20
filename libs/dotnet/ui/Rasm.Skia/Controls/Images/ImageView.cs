using System.Numerics;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Input;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Parts;
using Rasm.Skia.Plotting;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Controls.Images;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ImageView(Content<ImageSource> Source) : View.Component {
    internal static PlotPlane.Cartesian Normalized { get; } = new(new Axis.Linear(AxisRange.Unit), new Axis.Linear(new AxisRange(1f, 0f)));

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
        => PlotPlane.Cartesian.FromBounds(pixels, PhysicalAxis.Vertical).ToOption().Map(static PlotPlane (plane) => plane);

    internal static Option<Plotted> Projected(View image, SKRect bounds)
        => Framed(bounds).Map(plane => new Plotted(plane, new Pinned(Vector2.Zero, image) { Span = Vector2.One }));
}

public closed record ImageMark {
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
            Point point => new Part.Drag<UnitPoint>(point.Value, Grips.Point) { Ground = CursorShape.Crosshair }.Drawn(ImageView.Normalized),
            Line line => new Part.Drag<UnitLine>(line.Value, Grips.Line).Drawn(ImageView.Normalized,
                line.Value.Value.Map(held => {
                    Vector2 start = held.From.Vector;
                    Vector2 end = held.To.Vector;
                    View path = new View.Mark(new Figure.Path([start, end])) { Style = new(StyleRole.Needle) };
                    return line.Measure.Map(measure => new View.Plotted(ImageView.Normalized,
                        new Pinned(ImageView.Normalized.Center, path),
                        new Pinned(Vector2.Lerp(start, end, (float)Fraction.Half), measure((end - start) * extent)) { Align = UnitPoint.Center }).Grown())
                        .IfNone(path);
                }).ToSeq()),
            Region region => new Part.Drag<UnitRect>(region.Value,
                Grips.Rect(region.Aspect.Bind(wide => extent.X > 0f ? Factor.Validated((float)wide * extent.Y / extent.X).ToOption() : None))).Drawn(ImageView.Normalized,
                region.Value.Value.Bind(static held => Figure.Region.Spanning(held.Low.X, held.High.X, held.Low.Y, held.High.Y))
                    .Map(static figure => (View)new View.Mark(figure) { Style = new(StyleRole.Ring) }).ToSeq()),
            Compare compare => new View.Layers(
                new View.Plotted(ImageView.Normalized, (from source in compare.Before.Current
                                                        from at in compare.At.Value
                                                        from frame in ImageView.Projected(new View.Image(source) { Rules = rules }, SKRect.Create(at, 1f))
                                                        select new Pinned(Vector2.Zero, frame.Grown()) { Span = new Vector2(at, 1f) }).ToSeq()).Grown(),
                new Part.Drag<Fraction>(compare.At, s_split).Drawn(ImageView.Normalized,
                    compare.At.Value.Map(static at => (View)new View.Mark(new Figure.Path([new Vector2(at, 0f), new Vector2(at, 1f)])) { Style = new(StyleRole.Needle) }).ToSeq())),
        };
}

public sealed record Loupe(UnitRect Lens, Filter.Magnify Magnify) {
    public Option<UnitRect> Frame { get; init; }

    internal View Drawn(View image)
        => ImageView.Projected(image, new SKRect(Lens.Low.X, Lens.Low.Y, Lens.High.X, Lens.High.Y))
            .Map(placed => (placed with {
                Style = new(StyleRole.Ring) { Rules = new([(StyleRole.Ring, ViewStyle.Empty with { Clip = Clipping.Content, Filters = Seq<Filter>(Magnify) })]) },
            }).Grown()).IfNone(static () => new View.Layers());
}
