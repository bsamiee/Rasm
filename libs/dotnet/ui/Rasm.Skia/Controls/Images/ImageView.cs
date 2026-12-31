using System.Numerics;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Figures;
using Rasm.Skia.Input;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Controls.Images;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly union ImageOverlay(View, ImageMark, Positioned);

public sealed record ImageView(ItemPicture Picture) : View.Component {
    private static readonly ImageRules s_defaultRules = ImageRules.Default with { Fit = ImageFit.Contain, Rendering = ImageRendering.Pixelated };

    public static PlotPlane.Cartesian Plane { get; } = PlotPlane.Cartesian.Unit with { Y = new AxisRange(1f, 0f) };

    public Option<ImageComparison> Compared { get; init; }
    public Option<Interaction.Navigate> Navigation { get; init; }
    public Option<string> Caption { get; init; }
    public Seq<ImageOverlay> Overlays { get; init; }
    public Option<Loupe> Loupe { get; init; }
    public ImageRules Rules { get; init; } = s_defaultRules;
    public ImageRegistration Registration { get; init; } = ImageRegistration.Whole;
    public ElementStyle Backing { get; init; } = ElementStyle.None;
    public bool ClampView { get; init; } = true;
    public Option<Func<Option<UnitPoint>, IO<Unit>>> Hovered { get; init; }

    public Option<PlotPlane> Fit => Picture.Size.Bind(size => Registration.DisplayExtent(size, Rules)).Bind(Framed);

    private Option<PlotPlane> Navigated => Navigation.Bind(static navigate => navigate.Plane.Value);

    public Option<float> Zoom(float across)
        => from span in (Navigated || Fit).Bind(static plane => plane.Dimension(PhysicalAxis.Horizontal))
                .Map(static axis => float.Abs(axis.Domain.Span))
           where span is > 0f and < float.PositiveInfinity && across is > 0f and < float.PositiveInfinity
           let zoom = (float)((double)across * (float)Rules.Density / span)
           where zoom is > 0f and < float.PositiveInfinity
           select zoom;

    public override View Build(BuildContext context) {
        View content = Picture switch {
            ItemPicture.Loaded { Content: var loaded } => Loaded(loaded, context),
            ItemPicture.Live live => new LivePicture(live) {
                Rules = Rules, Registration = Registration, Backing = Backing, Presentation = Some<Func<Content<ImageSource>, View>>(arrived => Loaded(arrived, context)),
            },
            ItemPicture.Drawn drawn => (Picture.Size || Some(context.Measure(drawn.View).ToSizeI()).Filter(static size => size is { Width: > 0, Height: > 0 }))
                .Bind(size => Placed(drawn, size, context)).IfNone(() => Registration.Place(drawn.View)),
        };
        Seq<string> names = Compared.Map(static compared => compared.Pictures.Choose(static picture => picture.Name)).IfNone([]) + Caption.ToSeq();
        return content with {
            Accessibility = content.Accessibility with {
                Role = content.Accessibility.Role || Some(AccessibilityRole.Image),
                Label = names.IsEmpty ? content.Accessibility.Label : context.Format.Listed(names),
            },
        };
    }

    internal static Option<View> Projected(View image, SKRect bounds)
        => PlotPlane.Cartesian.FromBounds(bounds.Standardized, PhysicalAxis.Vertical).ToOption()
            .Map<View>(plane => new Plotted(plane, new Positioned(Vector2.Zero, image.Grown()) { Span = Vector2.One }) { Style = ImageRegistration.Clipped });

    internal static Option<Positioned> InWindow(SKRect bounds, Func<View> draw)
        => ImageRules.FinitePositive(bounds.Size)
            ? new Positioned(bounds.Location, draw().Grown()) { Span = new Vector2(bounds.Width, bounds.Height) }
            : None;

    private View Loaded(Content<ImageSource> content, BuildContext context)
        => content is Content<ImageSource>.Empty or Content<ImageSource>.Failed ? Backing.Stated(content)
            : content.Drawn(source => Placed(content, source.Info.Size, context).IfNone(Empty));

    private Option<View> Placed(ItemPicture shown, SKSizeI size, BuildContext context) {
        return from extent in Registration.DisplayExtent(size, Rules)
               from fit in Framed(extent)
               select Staged(fit, extent);

        View Staged(PlotPlane fit, Vector2 extent) {
            PlotPlane active = Navigated.Map(plane =>
                (plane, fit) is (PlotPlane.Cartesian { FrameFit.IsNone: true, FrameAspect.IsNone: true } cartesian, PlotPlane.Cartesian fitted)
                    ? cartesian with { FrameFit = fitted.FrameFit } : plane).IfNone(fit);
            ImageRules rules = active is PlotPlane.Cartesian || Rules.Fit == ImageFit.Contain || Registration.Transposed ? Rules with { Fit = ImageFit.Stretch } : Rules;
            ImageRegistration shared = Registration.Cropped(rules.SourceCrop(size), size);
            ImageRules inherited = rules with { Source = None };
            ImageComparison compared = Compared.IfNone(static () => new ImageComparison());
            return (compared with {
                Pictures = compared.Pictures.Add(new ComparedPicture(shown) { Name = Caption, Registration = Registration, Rules = rules }),
                Shown = compared.Shown is ComparisonMode.Wipe wipe && (Navigation.IsSome || Overlays.Exists(static overlay => overlay is ImageMark)) ? wipe with { FollowsPress = false } : compared.Shown,
            }).Staged(context, fit.Proportion, mirrors: false, (picture, rendering) => picture.Placed(shared, inherited, rendering), Stage);

            Positioned Covered(View view) => new(Vector2.Zero, view) { Span = extent };
            Positioned Scaled(Positioned pin) => pin with { At = pin.At * extent, Span = pin.Span.Map(span => span * extent) };

            View Stage(Func<Option<ImageRendering>, View> pictured, Seq<View> dividers, Seq<View> captions) {
                View pictures = pictured(None);
                Option<Positioned> lens = from loupe in Loupe
                                          from sample in loupe.Drawn(loupe.Rendering.IsSome ? pictured(loupe.Rendering) : pictures)
                                          from pin in InWindow(ImageRegistration.Bounds(loupe.Frame.IfNone(loupe.Lens)), () => sample)
                                          select Scaled(pin);
                Plotted stage = new(active,
                    Seq(Covered(lens.IsSome ? pictures : Backing.Behind(pictures)))
                    + Overlays.Choose(overlay => overlay switch {
                        View view => Some(Covered(view)),
                        ImageMark mark => Some(Covered(mark.Drawn(extent))),
                        null or Positioned => None,
                    })
                    + dividers.Map(Covered)
                    + lens.ToSeq()
                    + Overlays.Choose(overlay => overlay is Positioned pin ? Some(Scaled(pin)) : None)) {
                    Style = lens.IsSome ? ImageRegistration.Isolated : ImageRegistration.Clipped,
                    Behavior = Behavior.None with {
                        Interaction = Navigation.Map<Interaction>(navigate => navigate with {
                            Plane = navigate.Plane with { Default = navigate.Plane.Default || Some(fit) },
                            Bounds = navigate.Bounds || Some(fit).Filter(_ => ClampView),
                            Natural = navigate.Natural || Some(new Vector2((float)rules.Density)),
                        }),
                    },
                    BoxSizing = ImageComparison.Framed(fit.Proportion),
                    Hovered = Hovered.Map<Func<Option<Vector2>, IO<Unit>>>(report => at => report(at.Bind(point => {
                        Vector2 unitPoint = point / extent;
                        return unitPoint is { X: >= 0f and <= 1f, Y: >= 0f and <= 1f } ? Some(UnitPoint.Clamped(unitPoint)) : None;
                    }))),
                };
                Seq<View> grounded = lens.IsSome && Backing != ElementStyle.None
                    ? [new Plotted(active, Covered(Backing.Drawn())) { Style = ImageRegistration.Clipped }, stage.Grown()] : [stage];
                return grounded.Count is 1 && captions.IsEmpty ? stage : new Layers(grounded + captions) { BoxSizing = stage.BoxSizing };
            }
        }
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
}

public closed record ImageMark {
    public sealed record Point(Bound<UnitPoint> Value) : ImageMark;

    public sealed record Line(Bound<UnitLine> Value) : ImageMark {
        public Option<Func<Vector2, View>> Measure { get; init; }
    }

    public sealed record Region(Bound<UnitRect> Value) : ImageMark {
        public Option<Factor> Aspect { get; init; }
    }

    private static readonly Grips<UnitRect> s_freeRect = Grips.Rect(None);

    public View Drawn(Vector2 extent)
        => this switch {
            Point point => new Interaction.Drag<UnitPoint>(point.Value, Grips.Point) { Ground = CursorShape.Crosshair }.Drawn(ImageView.Plane),
            Line line => new Interaction.Drag<UnitLine>(line.Value, Grips.Line).Drawn(ImageView.Plane,
                line.Value.Value.Map(held => {
                    Vector2 start = held.From.Vector;
                    Vector2 end = held.To.Vector;
                    View path = new View.Mark(new Figure.Path([start, end])) { Style = StyleRole.Needle };
                    return line.Measure.Map(measure => new View.Plotted(ImageView.Plane,
                        path,
                        new Positioned(Vector2.Lerp(start, end, Fraction.Half), measure((end - start) * extent)) { Align = UnitPoint.Center }).Grown()).IfNone(path);
                }).ToSeq()),
            Region region => new Interaction.Drag<UnitRect>(region.Value,
                region.Aspect.Bind(wide => Factor.Validated((float)((double)(float)wide * extent.Y / extent.X)).ToOption())
                    .Map(static aspect => Grips.Rect(aspect)).IfNone(s_freeRect)).Drawn(ImageView.Plane,
                region.Value.Value.Bind(static held => Figure.Region.Spanning(new SKRect(held.Low.X, held.Low.Y, held.High.X, held.High.Y)))
                    .Map<View>(static figure => new View.Mark(figure) { Style = StyleRole.Ring }).ToSeq()),
        };
}

public sealed record Loupe(UnitRect Lens, Option<FilterEffect.Magnify> Magnify = default) {
    private static readonly StyleRole s_lens = new();
    private static readonly StyleRole s_shell = new();
    private static readonly ViewStyle s_replacement = ImageRegistration.Viewport with { Blend = SKBlender.CreateBlendMode(SKBlendMode.Src) };

    public Option<UnitRect> Frame { get; init; }
    public Option<ImageRendering> Rendering { get; init; }
    public Option<Shape> Shape { get; init; }

    internal Option<View> Drawn(View image)
        => ImageView.Projected(image, ImageRegistration.Bounds(Lens)).Map<View>(placed => new View.Layers(
            placed.Grown() with { Style = ElementStyle.Styled(s_lens, s_replacement with { Filters = Magnify.Map<FilterEffect>(static held => held).ToSeq() }) },
            new View.Layers { Style = ElementStyle.Styled(StyleRole.Ring, ViewStyle.Empty with { Shape = Shape }) }.Grown()) {
            Style = ElementStyle.Styled(s_shell, ViewStyle.Unpainted with { Clips = true, Shape = Shape }),
        });
}
