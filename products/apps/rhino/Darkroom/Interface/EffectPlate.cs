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
        float pitch = context.Theme.Control;
        float compact = float.Min(context.Width, 4f * pitch);
        float preferred = float.Clamp(context.Width * 0.55f, compact, 7f * pitch);
        return new View.Fitted(
            Beside(preferred),
            Beside(compact),
            new View.Flex(PhysicalAxis.Vertical, Caption.Stretched(PhysicalAxis.Horizontal),
                new View.Flex(PhysicalAxis.Horizontal, Sized(compact)) { Align = UnitPoint.BottomTrailing }) { Gap = Gap.Inner })
            .Stretched(PhysicalAxis.Horizontal);

        View Beside(float width)
            => new View.Flex(PhysicalAxis.Horizontal,
                Caption with { BoxSizing = new BoxSizing(Sizing.Fill with { Limits = new(new Metric.Controls(3f), None) }, Sizing.Content) },
                Sized(width)) { Gap = Gap.Inner, Align = UnitPoint.Center }.Stretched(PhysicalAxis.Horizontal);
    }

    private View.Layers Sized(float width) {
        ColorValue edge = Near && Enabled ? new ColorValue.Hue(PaletteHue.Mark)
            : DarkroomInterface.Inked(Fraction.Create(Enabled ? 0.23f : 0.10f));
        View card = new View.Layers(Picture.Grown() with {
            Style = Picture.Style with { Opacity = Enabled ? Fraction.MaxValue : Fraction.Create(0.1f) },
        }) {
            Style = new(s_edge) {
                Rules = new([
                (s_edge, ViewStyle.Unpainted with {
                    Strokes = Seq(new Stroke(edge)),
                    Lengths = [(StyleLength.Stroke, new Metric.Points(Near ? 1.5f : 1f)), (StyleLength.Radius, new Metric.Points(0f))],
                }),
                (StyleRole.Well, ViewStyle.Unpainted with {
                    Fills = Seq<Material>(new Material.Solid(DarkroomInterface.Inked(Fraction.Create(0.14f)))),
                }),
            ])
            },
        };
        return ProjectedCard.Fit(Aspect, s_tilt, new SKSize(width, width))
            .Map(sheet => sheet.Drawn(card, lift: Near ? 4f : 0f, inset: new SKSize(1f, 5f)))
            .IfNone(static () => new View.Layers());
    }
}

internal sealed record Film(DarkroomState Room, Effect Effect, bool Amplified) : View.Component {
    public override View Drawn(Context context) {
        bool light = !context.Theme.Dark;
        return new LivePicture(new ItemPicture.Live((Room.Picture.SourceId, Room.Picture.Revision, Room.Stack, Effect.Id, Amplified, light),
            extent => RenderPicture.Film(PictureCache.Of(Room.Document), Room, Effect with { On = true }, DarkroomWords.FilmGain(Amplified), light, extent)
                .Map(static produced => produced.Image))).Grown();
    }
}
