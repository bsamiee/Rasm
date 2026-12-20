using Darkroom.Interface.Picture;
using Rasm.Imaging.Effects;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Parts;
using Rasm.Skia.Styling;
using Rasm.Skia;
using SkiaSharp;

namespace Darkroom.Interface.Grading;

internal sealed record EffectPlate(View Caption, Option<View> Picture, Factor Aspect, bool Enabled, bool Near, bool Selected = false) : View.Component {
    private static readonly SKMatrix s_tilt = new(0.745f, -0.4f, 0f, 0.152f, 0.335f, 0f, 0.018f, -0.052f, 1f);
    private static readonly StyleRole s_edge = new(StyleRole.Card);
    private static readonly StyleSheet s_plate = new([(s_edge, ViewStyle.Unpainted with {
        Strokes = Seq(new Stroke(DarkroomInterface.Inked(Fraction.Create(0.36f)))),
        Lengths = [(StyleLength.Stroke, new Metric.Stems(1f))],
        States = [
            (StyleState.Hovered, ViewStyle.Unpainted with { Strokes = Seq(new Stroke(new ColorValue.Ink(Ink.Strong))) }),
            (StyleState.Chosen, ViewStyle.Unpainted with { Strokes = Seq(new Stroke(new ColorValue.Hue(PaletteHue.Mark))),
                Lengths = [(StyleLength.Stroke, new Metric.Stems(2f))] }),
        ],
    })]);

    internal Option<(IO<Unit> Run, string Name)> Inspection { get; init; }

    public override View Drawn(Context context)
        => Picture.Map(picture => {
            float gap = context.Theme.Points(Gap.Inset);
            float cap = context.Theme.Points(new Metric.Controls(7f));
            float alongside = context.Width * 0.47f - gap;
            View caption = Caption.Stretched(PhysicalAxis.Horizontal);
            return alongside >= context.Theme.Points(new Metric.Controls(2.75f))
                ? new View.Flex(PhysicalAxis.Horizontal, caption, Sized(picture, float.Min(alongside, cap))) { Gap = Gap.Inset, Align = UnitPoint.Center }
                : new View.Flex(PhysicalAxis.Vertical, caption, Sized(picture, float.Min(context.Width, cap))) { Gap = Gap.Inner };
        }).Map<View>(static row => row.Stretched(PhysicalAxis.Horizontal)).IfNone(() => Caption.Stretched(PhysicalAxis.Horizontal));

    private View Sized(View picture, float width) {
        View card = new View.Layers(picture.Grown() with {
            Style = picture.Style with {
                Opacity = Enabled || Selected ? Fraction.MaxValue : Fraction.Half,
            }
        }) {
            Style = new(s_edge) { Rules = s_plate, States = Selected ? [StyleState.Chosen] : Near ? [StyleState.Hovered] : [] },
            Behavior = Behavior.None with {
                Part = Inspection.Map<Part>(held => new Part.Press(_ => held.Run)),
                Help = Inspection.Map<View>(static held => new View.Text(held.Name)),
            },
            Spoken = Inspection.Map(held => Accessible.Derived with { Role = AccessRole.Button, Label = held.Name })
                .IfNone(Accessible.Derived),
        };
        return ProjectedCard.Fit(Aspect, s_tilt, new SKSize(float.Max(0f, width - 2f), width))
            .Map<View>(sheet => sheet.Drawn(card, inset: new SKSize(1f, 3f))).IfNone(static () => new View.Layers());
    }
}

internal sealed record Film(DarkroomState Room, Effect Effect, bool Emphasized) : View.Component {
    public override View Drawn(Context context) => new LivePicture(Pictured(Room, Effect, Emphasized, light: !context.Theme.Dark)) {
        Presentation = Some<Func<Content<ImageSource>, View>>(static content => content switch {
            Content<ImageSource>.Failed { Error: var error } => new View.Flex(PhysicalAxis.Vertical,
                new View.Text(error.Message) { MaxLines = 3, Role = TypeRole.Note }) {
                Align = UnitPoint.Center,
                Style = new(StyleRole.Well) { States = [StyleState.Refused] },
                Spoken = Accessible.Derived with { Role = AccessRole.Image, Label = error.Message },
            }.Grown(),
            Content<ImageSource>.Pending or Content<ImageSource>.Ready => content.Current.Map<View>(static source => new View.Image(source) {
                Rules = new ImageRules { Fit = ImageFit.Contain },
            }.Grown()).IfNone(Backing),
            Content<ImageSource>.Empty => Backing(),
        }),
    }.Grown();

    private static View Backing() => new View.Layers { Style = new(StyleRole.Well) }.Grown();

    internal static ItemPicture.Live Pictured(DarkroomState room, Effect effect, bool emphasized, bool light)
        => new((room.Picture.SourceId, room.Picture.Revision, room.Stack, effect.Id, emphasized, light),
            extent => RenderPicture.Film(PictureCache.Of(room.Document), room, effect with { On = true }, DarkroomWords.FilmGain(emphasized), light, extent)
                .Map(static produced => produced.Image));
}
