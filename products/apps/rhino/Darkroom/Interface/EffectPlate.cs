using Rasm.Imaging.Effects;
using Rasm.UI;
using Rasm.UI.Controls;
using Rasm.UI.Editing.Values;
using Rasm.UI.Layout;
using Rasm.UI.Media;
using Rasm.UI.Styling;
using SkiaSharp;

namespace Darkroom.Interface;

internal sealed record EffectPlate(View Caption, View Picture, bool Enabled, bool Open, bool Near) : View.Component {
    private static readonly SKMatrix s_tilt = new(0.745f, -0.4f, 0f, 0.152f, 0.335f, 0f, 0f, 0f, 1f);
    private static readonly SKSize s_stock = new(170f, 115f);
    private static readonly SKRect s_projection = s_tilt.MapRect(SKRect.Create(s_stock));
    private static readonly StyleRole s_edge = new();

    public override View Drawn(Context context) {
        float pitch = context.Theme.Control;
        float preferred = float.Clamp(context.Width * 0.59f, 3f * pitch, s_projection.Width);
        return new View.Fitted(
            Beside(preferred),
            Beside(3f * pitch),
            new View.Flex(PhysicalAxis.Vertical, Caption.Stretched(PhysicalAxis.Horizontal),
                new View.Flex(PhysicalAxis.Horizontal, Sized(3f * pitch)) { Align = UnitPoint.BottomTrailing }) { Gap = Gap.Inner })
            .Stretched(PhysicalAxis.Horizontal);

        View Beside(float width)
            => new View.Flex(PhysicalAxis.Horizontal,
                Caption with { BoxSizing = new BoxSizing(Sizing.Fill with { Limits = new(new Metric.Controls(2.35f), None) }, Sizing.Content) },
                Sized(width)) { Gap = Gap.Inner, Align = UnitPoint.Center }.Stretched(PhysicalAxis.Horizontal);
    }

    private View Sized(float width) {
        float scale = width / s_projection.Width;
        float height = scale * s_projection.Height;
        float lift = Near ? 4f : 0f;
        ColorValue edge = Open ? new ColorValue.Hue(PaletteHue.Mark) : DarkroomInterface.Inked(Fraction.Create(Near ? 0.68f : Enabled ? 0.32f : 0.10f));
        return new View.Layers(new View.Layers(), new View.Layers(Picture.Grown() with {
            Style = Picture.Style with { Opacity = Enabled ? Fraction.MaxValue : Fraction.Create(0.1f) },
        }) {
            BoxSizing = new BoxSizing(DarkroomInterface.Fixed(s_stock.Width * scale), DarkroomInterface.Fixed(s_stock.Height * scale)),
            Style = new(s_edge) {
                Transform = s_tilt.PostConcat(SKMatrix.CreateTranslation(0f, -lift)),
                Rules = new([(s_edge, ViewStyle.Unpainted with {
                    Strokes = Seq(new Stroke(edge)),
                    Lengths = [(StyleLength.Stroke, new Metric.Points(Open ? 1.5f : 1f)), (StyleLength.Radius, new Metric.Points(0f))],
                })]),
            },
        }) {
            Align = UnitPoint.Center,
            BoxSizing = new BoxSizing(DarkroomInterface.Fixed(width + 2f), DarkroomInterface.Fixed(height + 10f)),
        };
    }
}

internal sealed record Film(DarkroomState Room, Effect Effect, bool Near) : View.Component {
    public override View Drawn(Context context) {
        bool light = !context.Theme.Dark;
        return new LivePicture(new ItemPicture.Live((Room.Picture.SourceId, Room.Picture.Revision, Room.Stack, Effect.Id, Near, light),
            extent => RenderPicture.Film(PictureCache.Of(Room.Document), Room, Effect with { On = true }, DarkroomWords.FilmGain(Near), light, extent)
                .Map(static produced => produced.Image))).Grown();
    }
}
