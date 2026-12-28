using Rasm.Editing.Values;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;
using SkiaSharp;
using Wacton.Unicolour;

namespace MaterialStudio.Interface;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class StudioTheme {
    internal const float Control = 30f;

    private static readonly Backdrop.Blur s_frost = new(new StyleLength(20f)) { Saturation = 1.16d };
    private static readonly ColorValue.Ink s_ink = new(Ink.Strong);
    private static readonly ViewStyle s_chosen = ViewStyle.Contrasting(s_ink);
    private static readonly ViewStyle s_action = ViewStyle.Unpainted with {
        Text = s_ink,
        Lengths = [(LengthProperty.Radius, Gap.Inset), (LengthProperty.Inset, Gap.Cell)],
        States = [
            (StyleState.Hovered, new ViewStyle { Fills = Seq<Paint>(new Paint.Solid(s_ink with { Alpha = Fraction.Create(0.12f) })) }),
            (StyleState.Chosen, s_chosen), (StyleState.Primary, s_chosen),
            (StyleState.Pressed, s_chosen), (StyleState.Focused, new ViewStyle { Strokes = Seq(new Stroke(s_ink)) }),
        ],
    };

    internal static StyleRole Bar { get; } = new(StyleRole.Toolbar);
    internal static StyleRole Swatch { get; } = new();

    private static readonly StyleSheet s_rules = new([
        (Bar, ViewStyle.Unpainted with {
            Backdrop = s_frost,
            Fills = Seq<Paint>(new Paint.Solid(new ColorValue.Ground())),
            Text = s_ink,
            Lengths = [(LengthProperty.Gap, Gap.Inner), (LengthProperty.Inset, Gap.Cell), (LengthProperty.Radius, Gap.Group)],
            Within = [
                (StyleRole.Strip, ViewStyle.Unpainted),
                (StyleRole.Button, s_action with {
                    Lengths = [(LengthProperty.Inset, Gap.Inset), (LengthProperty.Extent, new StyleLength { Controls = 1f }), (LengthProperty.Radius, Gap.Inset)],
                }),
            ],
        }),
        (Swatch, ViewStyle.Unpainted with {
            Strokes = Seq(new Stroke(s_ink with { Alpha = Fraction.Create(0.18f) })), Lengths = [(LengthProperty.Radius, Gap.Inset)],
        }),
        (StyleRole.Menu, new ViewStyle {
            Lengths = [(LengthProperty.Inset, Gap.Cell), (LengthProperty.Radius, Gap.Group)],
            Within = [(StyleRole.ListRow, s_action)],
        }),
        (StyleRole.TabList, ViewStyle.Unpainted with {
            Lengths = [(LengthProperty.Gap, Gap.Inner)],
            Within = [(StyleRole.Tab, s_action)],
        }),
    ]);

    internal static Theme Themed(Theme host) => host with {
        Rules = host.Rules.Combine(StyleSheet.Hueless).Combine(s_rules),
        Metrics = host.Metrics with {
            Control = Control,
            Stated = [(Gap.Row, 2f), (Gap.Inner, 4f), (Gap.Cell, 5f), (Gap.Group, 12f), (Gap.Float, 10f), (Gap.Inset, 8f)],
        },
        TypeScale = host.TypeScale with {
            Stated = host.TypeScale.Stated
                .AddOrUpdate(TypeRole.Title, new TypeStyle(5, (int)SKFontStyleWeight.Medium, Ink.Strong))
                .AddOrUpdate(TypeRole.Heading, TypeRole.Heading.Default with { Weight = (int)SKFontStyleWeight.Medium }),
        },
        Rounding = host.Rounding with { Share = 0.2f, Most = new StyleLength(7f) },
        Tiers = host.Tiers.Map(static (tier, style) => tier == Tier.Body || tier == Tier.Modal
            ? style
            : style.Translucent(s_frost, new Unicolour(ColourSpace.Rgb, 0.095d, 0.101d, 0.105d), new Unicolour(ColourSpace.Rgb, 0.982d, 0.978d, 0.966d))),
    };
}
