using Darkroom.Pictures;
using Rasm.Editing.Values;
using Rasm.Imaging.Effects;
using Rasm.Skia;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Darkroom.Grading;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record EffectPlate(View Caption, Option<View> Picture, Factor Aspect, bool Enabled, bool Near, bool Selected = false) : View.Component {
    private static readonly SKMatrix s_tilt = new(0.745f, -0.4f, 0f, 0.152f, 0.335f, 0f, 0.018f, -0.052f, 1f);
    private static readonly StyleRole s_edge = new(StyleRole.Card);
    private static readonly StyleSheet s_plate = new([(s_edge, ViewStyle.Unpainted with {
        Strokes = Seq(new Stroke(PanelInterface.Inked(Fraction.Create(0.36f)))),
        Lengths = [(LengthProperty.Stroke, new StyleLength { Stems = 1f })],
        States = [
            (StyleState.Hovered, ViewStyle.Unpainted with { Strokes = Seq(new Stroke(new ColorValue.Ink(Ink.Strong))) }),
            (StyleState.Chosen, ViewStyle.Unpainted with { Strokes = Seq(new Stroke(new ColorValue.Hue(HueRole.Mark))),
                Lengths = [(LengthProperty.Stroke, new StyleLength { Stems = 2f })] }),
        ],
    })]);

    internal Option<(IO<Unit> Run, string Name)> Inspection { get; init; }

    public override View Build(BuildContext context)
        => Picture.Map(picture => {
            float gap = context.Theme.Points(Gap.Inset);
            float cap = context.Theme.Points(new StyleLength { Controls = 7f });
            float alongside = context.Width * 0.47f - gap;
            View caption = Caption.Stretched(PhysicalAxis.Horizontal);
            return alongside >= context.Theme.Points(new StyleLength { Controls = 2.75f })
                ? new Flex(PhysicalAxis.Horizontal, caption, Sized(picture, float.Min(alongside, cap))) { Gap = Gap.Inset, Align = UnitPoint.Center }
                : new Flex(PhysicalAxis.Vertical, caption, Sized(picture, float.Min(context.Width, cap))) { Gap = Gap.Inner };
        }).Map(static row => row.Stretched(PhysicalAxis.Horizontal)).IfNone(() => Caption.Stretched(PhysicalAxis.Horizontal));

    private View Sized(View picture, float width) {
        View card = new Layers(picture.Grown() with {
            Style = picture.Style with {
                Opacity = Enabled || Selected ? Fraction.MaxValue : Fraction.Half,
            }
        }) {
            Style = new(s_edge) { Rules = s_plate, States = Selected ? [StyleState.Chosen] : Near ? [StyleState.Hovered] : [] },
            Behavior = Behavior.None with {
                Interaction = Inspection.Map<Interaction>(held => new Interaction.Press(_ => held.Run)),
                Help = Inspection.Map<View>(static held => new Text(held.Name)),
            },
            Spoken = Inspection.Map(held => Accessible.Derived with { Role = AccessRole.Button, Label = held.Name })
                .IfNone(Accessible.Derived),
        };
        return ProjectedCard.Fit(Aspect, s_tilt, new SKSize(float.Max(0f, width - 2f), width))
            .Map<View>(sheet => sheet.Drawn(card, inset: new SKSize(1f, 3f))).IfNone(static () => new Layers());
    }
}

internal sealed record Film(Workspace Room, Effect Effect, bool Emphasized) : View.Component {
    public override View Build(BuildContext context) => new LivePicture(Pictured(Room, Effect, Emphasized, light: !context.Theme.Dark)) {
        Rules = ImageRules.Default with { Fit = ImageFit.Contain },
    }.Grown();

    internal static ItemPicture.Live Pictured(Workspace workspace, Effect effect, bool emphasized, bool light)
        => new((workspace.Picture.SourceId, workspace.Picture.Revision, workspace.Stack, effect.Id, emphasized, light),
            extent => RenderPicture.Film(PictureCache.Of(workspace.Document), workspace, effect with { On = true }, Wording.FilmGain(emphasized), light, extent)
                .Map(static produced => produced.Image));
}
