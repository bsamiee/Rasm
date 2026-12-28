using Rasm.Editing.Fields;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Controls.Images;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record ItemPicture {
    public sealed record Loaded(Content<ImageSource> Content) : ItemPicture;

    public sealed record Drawn(View View) : ItemPicture {
        public Option<SKSize> Footprint { get; init; }
        public FootprintPolicy FootprintPolicy { get; init; } = FootprintPolicy.Default;
    }

    public sealed record Live(object Identity, Func<SKSizeI, IO<ImageSource>> Render) : ItemPicture {
        public Option<object> Family { get; init; }
        public Option<Fin<ImageSource>> Arrived { get; init; }

        public Live(object identity, Func<SKSizeI, IO<SKImage>> render)
            : this(identity, size => render(size).Map(static image => (ImageSource)new ImageSource.Still(image))) { }
    }

    public Option<SKSizeI> Size
        => this switch {
            Loaded loaded => loaded.Content.Current.Map(static source => source.Info.Size),
            Drawn drawn => drawn.Footprint.Map(static footprint => footprint.ToSizeI()).Filter(static size => size is { Width: > 0, Height: > 0 }),
            Live => None,
        };

    public static implicit operator ItemPicture(ImageSource source) => new Loaded(new Content<ImageSource>.Ready(source));

    public static implicit operator ItemPicture(Content<ImageSource> content) => new Loaded(content);
}

public sealed record LivePicture(ItemPicture.Live Picture) : View.Component {
    private static readonly ImageRules s_cover = ImageRules.Default with { Fit = ImageFit.Cover };
    private static readonly Entrance s_fade = new Entrance.Fade();

    internal Option<Fin<ImageSource>> Shown { get => field || Picture.Arrived; init; }
    internal Option<ImageSource> Previous { get; init; }
    internal bool Replaced { get; init; }
    internal bool AwaitingReplacement { get; init; }
    public ImageRules Rules { get; init; } = s_cover;
    public ImageRegistration Registration { get; init; } = ImageRegistration.Whole;
    public ElementStyle Backing { get; init; } = StyleRole.Well;
    public Option<Func<Content<ImageSource>, View>> Presentation { get; init; }

    internal object EffectiveFamily => Picture.Family.IfNone(Picture.Identity);

    internal Option<ImageSource> ReadyImage => Shown.Bind(static result => result.ToOption()) || Previous;

    public override View Build(BuildContext context) {
        Content<ImageSource> content = Shown.Map(Content.Arrived).IfNone(() => new Content<ImageSource>.Pending { Prior = Previous });
        return Presentation.Map(draw => draw(content)).IfNone(() => content.Current.Map(source => Backing.Behind(
            Registration.Place(source, Rules, content is Content<ImageSource>.Ready && Replaced ? s_fade : ImageRegistration.Cut).Grown()) with {
            Accessibility = new() { Role = AccessibilityRole.Image },
        }).IfNone(() => Backing.Stated(content)));
    }

    internal static View Pictured(ItemPicture picture, Option<SKSize> footprint = default, Option<FootprintPolicy> policy = default)
        => ImageRegistration.Whole.Place(picture, s_cover with { Footprint = footprint, FootprintPolicy = policy.IfNone(s_cover.FootprintPolicy) });

    internal static View Propagate(View view, ImageRules inherited) {
        ImageRules measured = inherited with { Footprint = None };
        View Placed(View child) => Propagate(child, measured);
        View Filled(View child) => Propagate(child, inherited);
        ImageRules Merged(ImageRules local) => (local with { Footprint = local.Footprint.Filter(ImageRules.FinitePositive) }).Inherit(inherited) with {
            Scale = inherited.Scale || local.Scale,
        };

        return view switch {
            LivePicture live => live with { Rules = Merged(live.Rules) },
            Image image => image with { Rules = Merged(image.Rules) },
            ImageView viewer => viewer with { Rules = Merged(viewer.Rules) },
            ImageComparison comparison => comparison with { Rules = Merged(comparison.Rules) },
            Flex flex => flex with { Views = flex.Views.Map(Placed).Strict() },
            Grid grid => grid with { Rows = grid.Rows.Map(row => row.Map(Placed).Strict()).Strict() },
            Layers layers => layers with {
                Views = layers.Views.Map((child, index) => index is 0 || child.BoxSizing is { Width.Stretches: true, Height.Stretches: true }
                    ? Filled(child) : Placed(child)).Strict(),
            },
            Opening opening => opening with { Owner = Filled(opening.Owner) },
            List list => list with { Element = key => Placed(list.Element(key)) },
            Scroll scroll => scroll with { Content = Placed(scroll.Content) },
            Arranged arranged => arranged with { Views = arranged.Views.Map(Placed).Strict() },
            Fitted fitted => fitted with { First = Filled(fitted.First), Others = fitted.Others.Map(Filled).Strict() },
            Overflowing overflowing => overflowing with { Views = overflowing.Views.Map(Placed).Strict(), Rest = keys => Placed(overflowing.Rest(keys)) },
            Plotted plotted => plotted with { Views = plotted.Views.Map(pin => pin with { View = Placed(pin.View) }).Strict() },
            Text or Glyph or Mark or Native or Canvas or Component => view,
        };
    }
}
