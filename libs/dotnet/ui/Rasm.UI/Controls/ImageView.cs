using System.Numerics;
using Rasm.UI.Accessibility;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Values;
using Rasm.UI.Input;
using Rasm.UI.Layout;
using Rasm.UI.Media;
using Rasm.UI.Parts;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;
using SkiaSharp;

namespace Rasm.UI.Controls;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ImageView(Content<ImageSource> Image) : View.Component {
    public Option<Bound<PlotPlane>> View { get; init; }
    public Option<string> Caption { get; init; }
    public Seq<View> Overlays { get; init; }
    public Seq<ImageMark> Marks { get; init; }
    public Option<Loupe> Loupe { get; init; }
    public Option<ColorRamp> Scale { get; init; }
    public Option<Func<Option<UnitPoint>, IO<Unit>>> Hovered { get; init; }

    public Option<PlotPlane> Fit => Image.Current.Bind(static source => Framed(source.Info.Rect));

    public Option<float> Zoom(float across) => Shown.Bind(static view => view.Dimension(PhysicalAxis.Horizontal)).Map(axis => across / float.Abs(axis.Domain.Span));

    private Option<PlotPlane> Shown => View.Bind(static bound => bound.Value) || Fit;

    // --- [DRAWING]

    public override View Drawn(Context context)
        => (from view in Shown from source in Image.Current select (View: view, Source: source)).Match(
            Some: held => (View)new View.Layers(Plotted(held.View, held.Source, new Vector2(held.Source.Info.Width, held.Source.Info.Height)),
                new View.Stack(PhysicalAxis.Vertical, Caption.Map(static caption => (View)new View.Text(caption) { Style = new(StyleRole.OverlayCaption) }).ToSeq()) { Align = UnitPoint.Bottom }.Grown) {
                Spoken = Described,
            },
            None: () => new View.Layers { Style = Style.None with { States = Image.States }, Spoken = Described }.Stretched(PhysicalAxis.Horizontal));

    private View Plotted(PlotPlane view, ImageSource source, Vector2 extent)
        => new View.Plotted(view, Seq(new Pinned(Vector2.Zero, Pictured(source)) { Span = extent })
            + Overlays.Map(overlay => new Pinned(Vector2.Zero, overlay) { Span = extent })
            + Marks.Map(mark => new Pinned(Vector2.Zero, mark.Drawn(extent)) { Span = extent })
            + Loupe.Map(loupe => new Pinned(loupe.Lens.Low.Vector * extent, loupe.Drawn(Pictured(source))) { Span = (loupe.Lens.High.Vector - loupe.Lens.Low.Vector) * extent }).ToSeq()) {
            Style = Style.None with { States = Image.States },
            Behavior = Behavior.None with { Part = View.Map(bound => (Part)new Part.Navigate(bound with { Default = bound.Default || Fit }) { Natural = Vector2.One }) },
            Sizing = BoxSizing.Content with { Width = Sizing.Fill, Aspect = Factor.Validated(extent.X / extent.Y).ToOption() },
            Hovered = Hovered.Map<Func<Option<Vector2>, IO<Unit>>>(report => at => report(at.Map(point => new UnitPoint(Fraction.Clamped(point.X / extent.X), Fraction.Clamped(point.Y / extent.Y))))),
        };

    private View Pictured(ImageSource source) => new View.Image(source) { Rules = new ImageRules { Rendering = ImageRendering.Pixelated, Scale = Scale } };

    private Accessible Described => Accessible.Derived with { Role = AccessRole.Image, Label = Caption, Help = Image.Message };

    internal static Option<PlotPlane> Framed(SKRect pixels)
        => (AxisRange.Validated(pixels.Left, pixels.Right), AxisRange.Validated(pixels.Bottom, pixels.Top))
            .Apply(static (across, down) => (PlotPlane)new PlotPlane.Cartesian(new Axis.Linear(across), new Axis.Linear(down))).As().ToOption();
}

public closed record ImageMark {
    private static readonly PlotPlane.Cartesian s_unit = new(new Axis.Linear(AxisRange.Unit), new Axis.Linear(new AxisRange(1f, 0f)));
    private static readonly Grips<Fraction> s_split = Grips.Fixed(Lens<Fraction, Vector2>.New(static at => new Vector2(at, 0.5f), static to => _ => Fraction.Clamped(to.X)));

    public sealed record Point(Bound<UnitPoint> Value) : ImageMark;

    public sealed record Line(Bound<UnitLine> Value) : ImageMark;

    public sealed record Region(Bound<UnitRect> Value) : ImageMark {
        public Option<Factor> Aspect { get; init; }
    }

    public sealed record Compare(Content<ImageSource> Before, Bound<Fraction> At) : ImageMark;

    internal View Drawn(Vector2 extent)
        => this switch {
            Point point => new Part.Drag<UnitPoint>(point.Value, Grips.Point) { Ground = CursorShape.Crosshair }.Drawn(s_unit),
            Line line => new Part.Drag<UnitLine>(line.Value, Grips.Line).Drawn(s_unit,
                line.Value.Value.Map(static held => (View)new View.Mark(new Figure.Path([held.From.Vector, held.To.Vector])) { Style = new(StyleRole.Needle) }).ToSeq()),
            Region region => new Part.Drag<UnitRect>(region.Value, Grips.Rect(region.Aspect.Bind(wide => Factor.Validated((float)wide * extent.Y / extent.X).ToOption()))).Drawn(s_unit,
                region.Value.Value.Bind(static held => Figure.Region.Spanning(held.Low.X, held.High.X, held.Low.Y, held.High.Y)).Map(static figure => (View)new View.Mark(figure) { Style = new(StyleRole.Ring) }).ToSeq()),
            Compare compare => new View.Layers(
                new View.Plotted(s_unit, (from source in compare.Before.Current from at in compare.At.Value from clip in Clipped(at, source) select new Pinned(Vector2.Zero, clip) { Span = new Vector2(at, 1f) }).ToSeq()).Grown,
                new Part.Drag<Fraction>(compare.At, s_split).Drawn(s_unit,
                    compare.At.Value.Map(static at => (View)new View.Mark(new Figure.Path([new Vector2(at, 0f), new Vector2(at, 1f)])) { Style = new(StyleRole.Needle) }).ToSeq())),
        };

    private static Option<View> Clipped(Fraction at, ImageSource source)
        => AxisRange.Validated(0f, at).ToOption().Map(across => (View)new View.Plotted(new PlotPlane.Cartesian(new Axis.Linear(across), new Axis.Linear(new AxisRange(1f, 0f))),
            new Pinned(Vector2.Zero, new View.Image(source) { Rules = new ImageRules { Rendering = ImageRendering.Pixelated } }) { Span = Vector2.One }).Grown);
}

public sealed record Loupe(UnitRect Lens, Filter.Magnify Magnify) {
    internal View Drawn(View image)
        => (from across in AxisRange.Validated(Lens.Low.X, Lens.High.X).ToOption()
            from down in AxisRange.Validated(Lens.High.Y, Lens.Low.Y).ToOption()
            select (View)new View.Plotted(new PlotPlane.Cartesian(new Axis.Linear(across), new Axis.Linear(down)), new Pinned(Vector2.Zero, image) { Span = Vector2.One }) {
                Style = new(StyleRole.Ring) { Rules = new StyleSheet(HashMap((StyleRole.Ring, ViewStyle.Empty with { Filters = Seq<Filter>(Magnify) }))) },
            }.Grown).IfNone(() => new View.Layers());
}
