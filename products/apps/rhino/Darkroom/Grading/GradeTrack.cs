using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Skia;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Plotting;
using Rasm.Skia.Styling;

namespace Darkroom.Grading;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class GradeTrack {
    private const int ProofSteps = 9;
    private static readonly ElementStyle s_proof = Track(height: 26f, AxisRange.Unit, rule: 0.16f, rest: 0.80f, fill: 0.15f);
    private static readonly ElementStyle s_number = Track(height: 15f, AxisRange.Validated(4f / 15f, 11f / 15f).ThrowIfFail(), rule: 0.27f, rest: 0.67f, fill: 0.55f);

    internal static Slider<T> Of<T>(Bound<T> bound, bool proof = false, Option<View> label = default) where T : notnull
        => new(bound) { Label = label, Style = proof ? s_proof : s_number };

    private static ElementStyle Track(float height, AxisRange band, float rule, float rest, float fill) => ElementStyle.None with {
        Rules = new StyleSheet([
            (StyleRole.Track, Filled(0.145f) with { Shape = new Shape.Rounded(), Lengths = [(LengthProperty.Radius, new StyleLength()), (LengthProperty.Extent, new StyleLength())] }),
            (StyleRole.Grid, TrackLine(PanelInterface.Inked(Fraction.Create(rule)))),
            (StyleRole.Needle, TrackLine(PanelInterface.Inked(Fraction.Create(rest)))),
            (StyleRole.Handle, TrackLine(new ColorValue.Ground()) with {
                Fills = Seq<Paint>(new Paint.Solid(PanelInterface.Inked(Fraction.MaxValue))),
                States = [(StyleState.Hovered, ViewStyle.Unpainted with {
                    Fills = Seq<Paint>(new Paint.Solid(new ColorValue.Hue(HueRole.Mark))),
                })],
            }),
            (StyleRole.Span, Filled(fill)),
        ]).With(new SliderStyle {
            Caption = CaptionPlace.Above,
            MarksDefault = true,
            ShowsArrows = false,
            Band = band,
            Thumb = new BoxSizing(PanelInterface.Fixed(2f), PanelInterface.Fixed(height)),
        }),
    };

    private static ViewStyle Filled(float opacity) => ViewStyle.Unpainted with { Fills = Seq<Paint>(new Paint.Solid(PanelInterface.Inked(Fraction.Create(opacity)))) };

    private static ViewStyle TrackLine(ColorValue ink) => ViewStyle.Unpainted with {
        Strokes = Seq(new Stroke(ink)),
        Lengths = [(LengthProperty.Stroke, new StyleLength { Stems = 1f })],
    };

    internal static Field<Workspace, T> WithSamples<T>(Property<Workspace, T> property, bool pictured = true) where T : notnull
        => new Field<Workspace, T>(property).Sampled(Conversions.Present<(int, Func<Workspace, Option<ItemPicture>>)>(pictured, (ProofSteps, static stepped =>
            EffectRows.Patch(stepped, stepped.Stack, EffectScale.Broad, stepped.View.Spot))));
}
