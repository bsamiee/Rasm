using Rasm.Imaging.Effects;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Skia;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Plotting;
using Rasm.Skia.Styling;

namespace Darkroom.Interface.Grading;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class GradeTrack {
    private const int ProofSteps = 9;
    private static readonly StyleRole s_bed = new();
    private static readonly StyleSheet s_proofTrack = TrackStyle(proof: true);
    private static readonly StyleSheet s_numericTrack = TrackStyle(proof: false);

    internal static Bar<T> Of<T>(Bound<T> bound, bool proof = false, Option<View> label = default) where T : notnull {
        float height = proof ? 26f : 15f;
        float inset = proof ? 0f : 4f / height;
        AxisRange band = AxisRange.Validated(inset, 1f - inset).ThrowIfFail();
        View caption = bound.Refused.Match<View>(
            Some: static error => new View.Text(error.Message) { Style = new(StyleRole.Caption) { States = [StyleState.Refused] }, MaxLines = 1 },
            None: () => label.IfNone(() => new View.Text(bound.Name) { Role = TypeRole.Label, MaxLines = 1 }));
        return new Bar<T>(bound) {
            Key = bound.Key,
            Spoken = Accessible.Derived with { LabelledBy = caption.Key || Some(bound.Key.Caption()) },
            Neutral = bound.Default.Bind(static value => Domain.Number(value)),
            Band = band,
            Thumb = new BoxSizing(DarkroomInterface.Fixed(2f), DarkroomInterface.Fixed(height)),
            Behind = [new View.Mark(new Figure.Region { Second = band }) { Style = new(s_bed) }],
            Presentation = Some<Func<(View Track, View Entry), View>>(parts => new View.Flex(PhysicalAxis.Vertical,
                new View.Flex(PhysicalAxis.Horizontal, caption.Stretched(PhysicalAxis.Horizontal) with { Key = caption.Key || Some(bound.Key.Caption()) }, parts.Entry) {
                    Align = UnitPoint.Leading, Gap = Gap.Inner,
                }.Stretched(PhysicalAxis.Horizontal),
                parts.Track with { BoxSizing = new BoxSizing(Sizing.Fill, DarkroomInterface.Fixed(height)) }) {
                BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
                Gap = Gap.Inner,
                Style = new(None) { Rules = proof ? s_proofTrack : s_numericTrack },
            }),
        };
    }

    private static StyleSheet TrackStyle(bool proof) => new([
        (s_bed, ViewStyle.Unpainted with { Fills = Seq<Material>(new Material.Solid(DarkroomInterface.Inked(Fraction.Create(0.145f)))) }),
        (StyleRole.Grid, TrackLine(DarkroomInterface.Inked(Fraction.Create(proof ? 0.16f : 0.27f)))),
        (StyleRole.Needle, TrackLine(DarkroomInterface.Inked(Fraction.Create(proof ? 0.80f : 0.67f)))),
        (StyleRole.Handle, TrackLine(new ColorValue.Ground()) with {
            Fills = Seq<Material>(new Material.Solid(DarkroomInterface.Inked(Fraction.MaxValue))),
            States = [(StyleState.Hovered, ViewStyle.Unpainted with {
                Fills = Seq<Material>(new Material.Solid(new ColorValue.Hue(PaletteHue.Mark))),
            })],
        }),
        (StyleRole.Span, ViewStyle.Unpainted with {
            Fills = Seq<Material>(new Material.Solid(DarkroomInterface.Inked(Fraction.Create(proof ? 0.15f : 0.55f)))),
        }),
    ]);

    private static ViewStyle TrackLine(ColorValue ink) => ViewStyle.Unpainted with {
        Strokes = Seq(new Stroke(ink)),
        Lengths = [(StyleLength.Stroke, new Metric.Stems(1f))],
    };

    internal static Field<DarkroomState, T> WithSamples<T>(Property<DarkroomState, T> property, bool pictured = true) where T : notnull
        => new(property) {
            Steps = Conversions.Present<(int, Func<DarkroomState, Option<ItemPicture>>)>(pictured, (ProofSteps, static stepped =>
                EffectRows.Patch(stepped, stepped.Stack, EffectScale.Broad, stepped.View.Spot))),
        };
}
