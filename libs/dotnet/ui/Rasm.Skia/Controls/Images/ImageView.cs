using System.Numerics;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Input;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Parts;
using Rasm.Skia.Plotting;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Controls.Images;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ImageView(Content<ImageSource> Source) : View.Component {
    private static readonly ImageRules s_defaultRules = ImageRules.Default with { Fit = ImageFit.Contain, Rendering = ImageRendering.Pixelated };
    private static readonly ElementStyle s_isolated = ElementStyle.Styled(new StyleRole(),
        ImageRegistration.Viewport with { Blend = SKBlender.CreateBlendMode(SKBlendMode.SrcOver) });

    internal static PlotPlane.Cartesian Normalized { get; } = PlotPlane.Cartesian.Unit with { Y = new Axis.Linear(new AxisRange(1f, 0f)) };

    public Option<Bound<PlotPlane>> View { get; init; }
    public Option<string> Caption { get; init; }
    public Seq<View> Overlays { get; init; }
    public Seq<ImageMark> Marks { get; init; }
    public Option<Loupe> Loupe { get; init; }
    public ImageRules Rules { get; init; } = s_defaultRules;
    public ImageRegistration Registration { get; init; } = ImageRegistration.Whole;
    public ElementStyle Backing { get; init; } = ElementStyle.None;
    public bool ClampView { get; init; } = true;
    public (float Least, float Most) Magnification { get; init; } = (0f, float.PositiveInfinity);
    public Seq<(UnitPoint At, UnitPoint Align, View Content)> Labels { get; init; }
    public Option<Func<Option<UnitPoint>, IO<Unit>>> Hovered { get; init; }

    public Option<PlotPlane> Fit => Source.Current.Bind(source => Registration.DisplayExtent(source.Info.Size, Rules)).Bind(Framed);

    public Option<float> Zoom(float across)
        => from span in (View.Bind(static bound => bound.Value) || Fit).Bind(static plane => plane.Dimension(PhysicalAxis.Horizontal))
                .Map(static axis => float.Abs(axis.Domain.Span))
           where span is > 0f and < float.PositiveInfinity && across is > 0f and < float.PositiveInfinity
           let zoom = (float)((double)across * (float)Rules.Density / span)
           where zoom is > 0f and < float.PositiveInfinity
           select zoom;

    public override View Drawn(Context context) {
        View content = Source is Content<ImageSource>.Empty or Content<ImageSource>.Failed ? Backing.Stated(Source)
            : Source.Drawn(source => (from extent in Registration.DisplayExtent(source.Info.Size, Rules)
                                      from fit in Framed(extent)
                                      select Placed(fit, extent, source)).IfNone(Empty));
        return content with {
            Spoken = content.Spoken with {
                Role = content.Spoken.Role || Some(AccessRole.Image),
                Label = Caption || content.Spoken.Label,
            },
        };
    }

    private View Placed(PlotPlane fit, Vector2 extent, ImageSource source) {
        PlotPlane active = View.Bind(static bound => bound.Value).Map(plane =>
            (plane, fit) is (PlotPlane.Cartesian { FrameFit.IsNone: true, FrameAspect.IsNone: true } cartesian, PlotPlane.Cartesian fitted)
                ? cartesian with { FrameFit = fitted.FrameFit } : plane).IfNone(fit);
        ImageRules rules = active is PlotPlane.Cartesian || Rules.Fit == ImageFit.Contain || Registration.Transposed ? Rules with { Fit = ImageFit.Stretch } : Rules;
        Pinned Covered(View view) => new(Vector2.Zero, view) { Span = extent };
        View pictured = Registration.Place(source, rules);
        (View pictures, bool blended) = Pictures(pictured, rules, source.Info.Size);
        Option<Pinned> lens = from loupe in Loupe
                              from sample in loupe.Drawn(loupe.Rendering.Map(rendering => Registration.Place(source, rules with { Rendering = rendering })).IfNone(pictured))
                              from pin in InWindow(ImageRegistration.Bounds(loupe.Frame.IfNone(loupe.Lens)), () => sample)
                              select pin with { At = pin.At * extent, Span = pin.Span.Map(span => span * extent) };
        bool isolate = blended || lens.IsSome;
        Plotted stage = new(active,
            Seq(Covered(isolate ? pictures : Backing.Behind(pictures)))
            + Overlays.Map(Covered)
            + Marks.Map(mark => Covered(mark is ImageMark.Compare compare ? compare.HandleLayer() : mark.Drawn(extent, rules, Registration)))
            + lens.ToSeq()
            + Labels.Map(label => new Pinned(label.At.Vector * extent, label.Content) { Align = label.Align })) {
            Style = (isolate ? s_isolated : ImageRegistration.Clipped) with { States = Source.States },
            Behavior = Behavior.None with {
                Part = View.Map<Part>(bound => new Part.Navigate(bound with { Default = bound.Default || Some(fit) }) {
                    Bounds = ClampView ? Some(fit) : None,
                    Magnification = Magnification,
                    Natural = new Vector2((float)rules.Density),
                }),
            },
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill, Aspect = fit.Proportion },
            Hovered = Hovered.Map<Func<Option<Vector2>, IO<Unit>>>(report => at => report(at.Bind(point => {
                Vector2 unitPoint = point / extent;
                return unitPoint is { X: >= 0f and <= 1f, Y: >= 0f and <= 1f } ? Some(UnitPoint.Clamped(unitPoint)) : None;
            }))),
        };
        View grounded = isolate && Backing != ElementStyle.None
            ? new Layers(new Plotted(active, Covered(Backing.Drawn())) { Style = ImageRegistration.Clipped }, stage.Grown()) { BoxSizing = stage.BoxSizing }
            : stage;
        return Caption.Map<View>(caption => new Layers(grounded, new Flex(PhysicalAxis.Vertical,
            new Text(caption) { Style = StyleRole.OverlayCaption }) { Align = UnitPoint.Bottom }.Grown()) { BoxSizing = stage.BoxSizing }).IfNone(grounded);
    }

    private (View Picture, bool Blended) Pictures(View pictured, ImageRules rules, SKSizeI sourcePixels) {
        Seq<(ImageMark.Compare Compare, Fraction At)> comparisons = Marks.Choose(static mark => mark is ImageMark.Compare compare
            ? compare.At.Value.Map(at => (Compare: compare, At: at)) : None).Strict();
        (SKRect remainder, Seq<Pinned> layers, bool blended) = comparisons.FoldBack(
            (Remaining: ImageRegistration.Unit, Layers: Seq<Pinned>(), Blended: false), (state, split) => {
                PhysicalAxis along = split.Compare.Along;
                SKRect visible = SKRect.Intersect(state.Remaining, along.Spanned(ImageRegistration.Unit, 0f, split.At));
                Seq<Pinned> before = split.Compare.BeforeLayer(visible, rules, Registration, sourcePixels);
                return split.Compare.Blend.IsSome ? (state.Remaining, before + state.Layers, state.Blended || !before.IsEmpty)
                    : (SKRect.Intersect(state.Remaining, along.Spanned(ImageRegistration.Unit, split.At, split.At.Complement)), before + state.Layers, state.Blended);
            });
        return layers.IsEmpty && remainder == ImageRegistration.Unit ? (pictured, blended) : (new Plotted(Normalized,
            InWindow(remainder, () => remainder == ImageRegistration.Unit ? pictured : Projected(pictured, remainder).IfNone(Empty)).ToSeq() + layers).Grown(), blended);
    }

    private Option<PlotPlane> Framed(Vector2 extent) {
        Vector2 natural = extent / (float)Rules.Density;
        ImageFit fit = Registration.Transposed && Rules.Fit == ImageFit.Stretch ? ImageFit.Contain : Rules.Fit;
        return PlotPlane.Cartesian.FromBounds(SKRect.Create(extent.X, extent.Y), PhysicalAxis.Vertical).ToOption()
            .Map<PlotPlane>(plane => plane with {
                FrameAspect = fit == ImageFit.Contain || Registration.Transposed ? plane.Proportion : None,
                FrameFit = (fit, new SKSize(natural.X, natural.Y)),
            });
    }

    internal static Option<View> Projected(View image, SKRect bounds)
        => PlotPlane.Cartesian.FromBounds(bounds.Standardized, PhysicalAxis.Vertical).ToOption()
            .Map<View>(plane => new Plotted(plane, new Pinned(Vector2.Zero, image.Grown()) { Span = Vector2.One }) { Style = ImageRegistration.Clipped });

    internal static Option<Pinned> InWindow(SKRect bounds, Func<View> draw)
        => ImageRules.FinitePositive(bounds.Size)
            ? new Pinned(bounds.Location, draw().Grown()) { Span = new Vector2(bounds.Width, bounds.Height) }
            : None;
}

public closed record ImageMark {
    public sealed record Point(Bound<UnitPoint> Value) : ImageMark;

    public sealed record Line(Bound<UnitLine> Value) : ImageMark {
        public Option<Func<Vector2, View>> Measure { get; init; }
    }

    public sealed record Region(Bound<UnitRect> Value) : ImageMark {
        public Option<Factor> Aspect { get; init; }
    }

    public sealed record Compare(Content<ImageSource> Before, Bound<Fraction> At) : ImageMark {
        public PhysicalAxis Along { get; init; } = PhysicalAxis.Horizontal;
        public Option<ImageRegistration> Registration { get; init; }
        public Option<ImageRules> Rules { get; init; }
        public Option<SKBlender> Blend { get; init; }

        internal Seq<Pinned> BeforeLayer(SKRect bounds, ImageRules rules, ImageRegistration registration, Option<SKSizeI> reference = default)
            => ImageView.InWindow(bounds, () => {
                View before = Before.Drawn(source => Registration.IfNone(registration).Place(source, Rules.IfNone(() => rules with {
                    Source = rules.Source.Bind(_ => reference.Map(size => rules.SourceCrop(size, source.Info.Size))) || rules.Source,
                })));
                View viewport = Before.Current.IsSome ? ImageView.Projected(before, bounds).IfNone(View.Empty)
                    : new View.Layers(before.Grown()) { Style = ImageRegistration.Clipped };
                return Blend.Map(blender => viewport.Styled(ElementStyle.Styled(s_blend, ImageRegistration.Viewport with { Blend = blender }))).IfNone(viewport);
            }).ToSeq();

        internal View HandleLayer()
            => new Part.Drag<Fraction>(At, s_splits[Along]) { Ground = CursorShape.Resizing(Along) }.Drawn(ImageView.Normalized,
                At.Value.Map<View>(at => new View.Mark(new Figure.Path([Along.With(Vector2.Zero, at), Along.With(Vector2.One, at)])) {
                    Style = StyleRole.Needle,
                }).ToSeq());
    }

    private static readonly StyleRole s_blend = new();
    private static readonly Grips<UnitRect> s_freeRect = Grips.Rect(None);
    private static readonly HashMap<PhysicalAxis, Grips<Fraction>> s_splits = toHashMap(PhysicalAxis.Items.Select(static along =>
        (along, Grips.Along(PlotPlane.Track.Unit(along), Lens<Fraction, float>.New(static at => at, static to => _ => Fraction.Clamped(to))))));

    internal View Drawn(Vector2 extent, ImageRules rules, ImageRegistration registration)
        => this switch {
            Point point => new Part.Drag<UnitPoint>(point.Value, Grips.Point) { Ground = CursorShape.Crosshair }.Drawn(ImageView.Normalized),
            Line line => new Part.Drag<UnitLine>(line.Value, Grips.Line).Drawn(ImageView.Normalized,
                line.Value.Value.Map(held => {
                    Vector2 start = held.From.Vector;
                    Vector2 end = held.To.Vector;
                    View path = new View.Mark(new Figure.Path([start, end])) { Style = StyleRole.Needle };
                    return line.Measure.Map(measure => new View.Plotted(ImageView.Normalized,
                        new Pinned(ImageView.Normalized.Center, path),
                        new Pinned(Vector2.Lerp(start, end, Fraction.Half), measure((end - start) * extent)) { Align = UnitPoint.Center }).Grown()).IfNone(path);
                }).ToSeq()),
            Region region => new Part.Drag<UnitRect>(region.Value,
                region.Aspect.Bind(wide => Factor.Validated((float)((double)(float)wide * extent.Y / extent.X)).ToOption())
                    .Map(static aspect => Grips.Rect(aspect)).IfNone(s_freeRect)).Drawn(ImageView.Normalized,
                region.Value.Value.Bind(static held => Figure.Region.Spanning(new SKRect(held.Low.X, held.Low.Y, held.High.X, held.High.Y)))
                    .Map<View>(static figure => new View.Mark(figure) { Style = StyleRole.Ring }).ToSeq()),
            Compare compare => new View.Layers(new View.Plotted(ImageView.Normalized, compare.At.Value.ToSeq().Bind(at =>
                compare.BeforeLayer(compare.Along.Spanned(ImageRegistration.Unit, 0f, at), rules, registration))).Grown(), compare.HandleLayer()),
        };
}

public sealed record Loupe(UnitRect Lens, Option<Filter.Magnify> Magnify = default) {
    private static readonly StyleRole s_lens = new();
    private static readonly StyleRole s_shell = new();
    private static readonly ViewStyle s_replacement = ImageRegistration.Viewport with { Blend = SKBlender.CreateBlendMode(SKBlendMode.Src) };

    public Option<UnitRect> Frame { get; init; }
    public Option<ImageRendering> Rendering { get; init; }
    public Option<Shape> Shape { get; init; }

    internal Option<View> Drawn(View image)
        => ImageView.Projected(image, ImageRegistration.Bounds(Lens)).Map<View>(placed => new View.Layers(
            placed.Grown() with { Style = ElementStyle.Styled(s_lens, s_replacement with { Filters = Magnify.Map<Filter>(static held => held).ToSeq() }) },
            new View.Layers { Style = ElementStyle.Styled(StyleRole.Ring, ViewStyle.Empty with { Shape = Shape }) }.Grown()) {
            Style = ElementStyle.Styled(s_shell, ViewStyle.Unpainted with { Clips = true, Shape = Shape }),
        });
}
