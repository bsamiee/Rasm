using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Controls.Images;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record LivePicture(ItemPicture.Live Picture) : View.Component {
    private static readonly ImageRules s_cover = new() { Fit = ImageFit.Cover };

    internal Option<Fin<ImageSource>> Shown { get; init; }
    internal Option<ImageSource> Previous { get; init; }
    internal bool Replaced { get; init; }
    internal bool AwaitingReplacement { get; init; }
    public ImageRules Rules { get; init; } = s_cover;
    public Option<Func<Content<ImageSource>, View>> Presentation { get; init; }
    public Option<object> Family { get; init; }

    internal object EffectiveFamily => Family.IfNone(Picture.Identity);

    internal Option<ImageSource> ReadyImage
        => Shown.Bind(static result => result.ToOption()) | Previous;

    public override View Drawn(Context context) {
        Content<ImageSource> content = Shown.Map(Content.Arrived).IfNone(() => new Content<ImageSource>.Pending { Prior = Previous });
        return Presentation.Map(draw => draw(content)).IfNone(() => content switch {
            Content<ImageSource>.Failed failed => Well(content.States) with {
                Behavior = Behavior.None with { Help = Some<View>(new Text(failed.Error.Message) { Role = TypeRole.Note }) },
            },
            Content<ImageSource>.Ready or Content<ImageSource>.Pending or Content<ImageSource>.Empty =>
                content.Current.Map<View>(source => new Layers(Well([]), new Image(source) {
                    Rules = Rules,
                    Entrance = content is Content<ImageSource>.Ready && Replaced ? new Entrance.Fade() : new Entrance.Cut(),
                }.Grown())).IfNone(static () => Well([])),
        });
    }

    internal static View Pictured(ItemPicture picture, Func<ItemPicture.Live, Option<Fin<ImageSource>>> pictures,
        Option<SKSize> footprint = default, Option<FootprintPolicy> policy = default, Option<ColorRamp> scale = default)
        => Pictured(picture, pictures, s_cover with { Footprint = footprint, FootprintPolicy = policy.IfNone(s_cover.FootprintPolicy), Scale = scale });

    private static View Pictured(ItemPicture picture, Func<ItemPicture.Live, Option<Fin<ImageSource>>> pictures, ImageRules rules)
        => picture switch {
            ItemPicture.Still still => new Image(still.Source) { Rules = rules },
            ItemPicture.Drawn drawn => Propagated(drawn.View, rules with {
                Footprint = drawn.Footprint | rules.Footprint,
                FootprintPolicy = Preferred(drawn.FootprintPolicy, rules.FootprintPolicy),
            }, pictures),
            ItemPicture.Live live => new LivePicture(live) { Shown = pictures(live), Rules = rules },
        };

    private static FootprintPolicy Preferred(FootprintPolicy local, FootprintPolicy inherited)
        => local is FootprintPolicy.Exact { Budget.IsNone: true, IntrinsicLimit.IsNone: true, Overshoot: 1f } ? inherited : local;

    private static View Propagated(View view, ImageRules inherited, Func<ItemPicture.Live, Option<Fin<ImageSource>>> pictures) {
        View Draw(View child) => Propagated(child, inherited, pictures);
        ImageRules Merged(ImageRules local) => local with {
            Footprint = local.Footprint | inherited.Footprint,
            FootprintPolicy = Preferred(local.FootprintPolicy, inherited.FootprintPolicy),
            Scale = inherited.Scale | local.Scale,
        };
        ImageRules Divided(int columns, int rows) => inherited with {
            Footprint = inherited.Footprint.Map(size => new SKSize(size.Width / int.Max(1, columns), size.Height / int.Max(1, rows))),
        };

        return view switch {
            LivePicture live => live with { Shown = live.Shown | pictures(live.Picture), Rules = Merged(live.Rules) },
            Image image => image with { Rules = Merged(image.Rules) },
            Flex flex => Distributed(flex),
            Grid grid => Gridded(grid),
            Layers layers => layers with { Views = layers.Views.Map(Draw).Strict() },
            Opening opening => opening with { Owner = Draw(opening.Owner) },
            List list => list with { Element = key => Draw(list.Element(key)) },
            Scroll scroll => scroll with { Content = Draw(scroll.Content) },
            Fitted fitted => fitted with { First = Draw(fitted.First), Others = fitted.Others.Map(Draw).Strict() },
            Overflowing overflowing => overflowing with { Views = overflowing.Views.Map(Draw).Strict(), Rest = keys => Draw(overflowing.Rest(keys)) },
            Plotted plotted => plotted with { Views = plotted.Views.Map(pin => pin with { View = Draw(pin.View) }).Strict() },
            Text or Glyph or Mark or Native or Component => view,
        };

        Flex Distributed(Flex flex) {
            ImageRules share = flex.Axis.Map(horizontal: Divided(flex.Views.Count, 1), vertical: Divided(1, flex.Views.Count));
            return flex with { Views = flex.Views.Map(child => Propagated(child, share, pictures)).Strict() };
        }

        Grid Gridded(Grid grid) {
            ImageRules share = Divided(grid.Columns.Sizes.Count, grid.Rows.Count);
            return grid with { Rows = grid.Rows.Map(row => row.Map(cell => Propagated(cell, share, pictures)).Strict()).Strict() };
        }
    }

    private static View Well(HashSet<StyleState> states) => new Layers { Style = new(StyleRole.Well) { States = states } }.Grown();
}
