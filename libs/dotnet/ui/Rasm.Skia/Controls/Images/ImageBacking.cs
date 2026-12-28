using Rasm.Editing.Fields;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Controls.Images;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ImageBacking {
    private static readonly StyleRole s_surface = new();
    private static readonly ColorValue s_light = new ColorValue.Ground();
    private static readonly Seq<Paint> s_checker = [Paint.Effect.Validated(
        """
        uniform float cell;
        layout(color) uniform half4 light;
        layout(color) uniform half4 dark;
        half4 main(float2 p) {
            float2 q = floor(p / (cell > 0.0 ? cell : 1.0));
            half4 c = mod(q.x + q.y, 2.0) < 1.0 ? light : dark;
            return half4(c.rgb * c.a, c.a);
        }
        """,
        colors: [("light", new ColorValue.Current(ContextColor.Text)), ("dark", new ColorValue.Data())],
        lengths: [("cell", LengthProperty.Spacing)]).ThrowIfFail()];

    public static ElementStyle Filled(params Seq<Paint> fills) => ElementStyle.Styled(s_surface, ImageRegistration.Viewport with { Clips = None, Fills = fills });

    public static ElementStyle Checkerboard(Option<StyleLength> cell = default, Option<ColorValue> light = default, Option<ColorValue> dark = default)
        => ElementStyle.Styled(s_surface, ImageRegistration.Viewport with {
            Clips = None,
            Fills = s_checker,
            Text = light.IfNone(s_light),
            Lengths = ImageRegistration.Viewport.Lengths.Add(LengthProperty.Spacing, cell.IfNone(static () => new StyleLength(8f))),
        }) with {
            Series = new DataSeries(0u) {
                Color = dark.IfNone(() => new ColorValue.Mixed(light.IfNone(s_light), new ColorValue.Ink(Ink.Strong), Fraction.Create(0.14f))),
            },
        };

    extension(ElementStyle backing) {
        internal View Behind(View content) => backing == ElementStyle.None ? content : new View.Layers(backing.Drawn(), content.Grown());

        internal View Drawn(HashSet<StyleState> states = default, params Seq<View> content)
            => new View.Layers(content) { Style = backing with { States = backing.States + states } }.Grown();

        internal View Stated<T>(Content<T> content) where T : notnull {
            Option<string> message = content is Content<T>.Failed failed ? Some(failed.Error.Message) : content.Message;
            return backing.Drawn(content.States, message.Map<View>(static text => new View.Fitted(
                new View.Flex(PhysicalAxis.Vertical, new View.Text(text) { Role = TypeRole.Note, MaxLines = 3 }) { Align = UnitPoint.Center }.Grown(),
                View.Empty) { Along = PhysicalAxis.Vertical }).ToSeq()) with {
                Behavior = Behavior.None with { Help = message.Map<View>(static text => new View.Text(text) { Role = TypeRole.Note }) },
                Accessibility = new() { Role = content is Content<T>.Pending ? AccessibilityRole.ProgressBar : AccessibilityRole.Status, Help = message },
            };
        }
    }
}
