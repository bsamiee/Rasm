using Rasm.Imaging.Effects;
using Rasm.UI;
using Rasm.UI.Controls;
using Rasm.UI.Editing.Values;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Media;
using Rasm.UI.Styling;
using SkiaSharp;

namespace Darkroom.Interface;

internal sealed record EffectPlate(View Caption, View Picture, Factor Aspect, bool Enabled, bool Near) : View.Component {
    private static readonly SKMatrix s_tilt = new(0.745f, -0.4f, 0f, 0.152f, 0.335f, 0f, 0.018f, -0.052f, 1f);
    private static readonly StyleRole s_edge = new();

    public override View Drawn(Context context) {
        float caption = context.Theme.Points(new Metric.Controls(3f));
        float minimum = context.Theme.Points(new Metric.Controls(3.25f));
        float maximum = context.Theme.Points(new Metric.Controls(7f));
        float gap = context.Theme.Points(Gap.Inset);
        float available = context.Width - gap - caption;
        float beside = float.Clamp(available, minimum, maximum);
        return (available >= minimum
            ?
            new View.Flex(PhysicalAxis.Horizontal, Caption with {
                BoxSizing = new BoxSizing(Sizing.Fill with { Limits = new(new Metric.Points(caption), None) }, Sizing.Content),
            }, Sized(beside)) { Gap = Gap.Inset, Align = UnitPoint.Center }
            : new View.Flex(PhysicalAxis.Vertical, Caption.Stretched(PhysicalAxis.Horizontal),
                new View.Flex(PhysicalAxis.Horizontal, Sized(float.Min(context.Width, maximum))) { Align = UnitPoint.Trailing }) { Gap = Gap.Inner })
            .Stretched(PhysicalAxis.Horizontal);
    }

    private View.Layers Sized(float width) {
        ColorValue edge = Near && Enabled ? new ColorValue.Hue(PaletteHue.Mark)
            : DarkroomInterface.Inked(Fraction.Create(Enabled ? 0.23f : 0.10f));
        View card = new View.Layers(Picture.Grown() with {
            Style = Picture.Style with { Opacity = Enabled ? Fraction.MaxValue : Fraction.Create(Near ? 0.48f : 0.22f) },
        }) {
            Style = new(s_edge) {
                Rules = new([
                (s_edge, ViewStyle.Unpainted with {
                    Strokes = Seq(new Stroke(edge)),
                    Lengths = [(StyleLength.Stroke, new Metric.Points(Near ? 1.5f : 1f)), (StyleLength.Radius, new Metric.Points(0f))],
                }),
            ])
            },
        };
        return ProjectedCard.Fit(Aspect, s_tilt, new SKSize(float.Max(0f, width - 2f), width))
            .Map(sheet => sheet.Drawn(card, lift: Near ? 4f : 0f, inset: new SKSize(1f, 5f)))
            .IfNone(static () => new View.Layers());
    }
}

internal sealed record Film(DarkroomState Room, Effect Effect, bool Emphasized) : View.Component {
    public override View Drawn(Context context) => new LivePicture(Pictured(Room, Effect, Emphasized, light: !context.Theme.Dark)) {
        Presentation = Some<Func<Content<ImageSource>, View>>(content => content switch {
            Content<ImageSource>.Failed { Error: var error } => new View.Flex(PhysicalAxis.Vertical,
                new View.Text(error.Message) { MaxLines = 3, Role = TypeRole.Note }) {
                Align = UnitPoint.Center,
                Style = new(StyleRole.Well) { States = [StyleState.Refused] },
                Spoken = Accessible.Derived with { Role = AccessRole.Image, Label = error.Message },
            }.Grown(),
            _ => content.Current.Map<View>(source => new View.Image(source) { Rules = new ImageRules { Fit = ImageFit.Contain } }.Grown())
                .IfNone(static () => new View.Layers { Style = new(StyleRole.Well) }.Grown()),
        }),
    }.Grown();

    internal static ItemPicture.Live Pictured(DarkroomState room, Effect effect, bool emphasized, bool light)
        => new((room.Picture.SourceId, room.Picture.Revision, room.Stack, effect.Id, emphasized, light),
            extent => RenderPicture.Film(PictureCache.Of(room.Document), room, effect with { On = true }, DarkroomWords.FilmGain(emphasized), light, extent)
                .Map(static produced => produced.Image));
}
