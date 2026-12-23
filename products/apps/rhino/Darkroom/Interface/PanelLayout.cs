using Rasm.Skia;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Parts;
using Rasm.Skia.Styling;
using Rasm.RhinoCommon.UI;

namespace Darkroom.Interface;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class PanelLayout {
    private static readonly ColorValue s_ink = new ColorValue.Ink(Ink.Strong);
    private static readonly ColorValue s_failure = new ColorValue.Hue(PaletteHue.Failed);
    private static readonly StyleRole s_band = new();
    private static readonly StyleRole s_line = new();

    internal static View Stage((PhysicalAxis Axis, float Height) layout, View heading, Seq<View> sections, Seq<View> controls, Option<string> hint = default) {
        (PhysicalAxis axis, float height) = layout;
        bool wide = axis == PhysicalAxis.Horizontal;
        View title = heading with {
            BoxSizing = new BoxSizing(wide ? DarkroomInterface.Fixed(262f) : Sizing.Fill, DarkroomInterface.Fixed(wide ? 54f : height < 730f ? 47f : 52f)),
        };
        ViewStyle clear = ViewStyle.Unpainted with { Lengths = [(StyleLength.Gap, new Metric.Points(0f)), (StyleLength.Inset, new Metric.Points(0f))] };
        ViewStyle linked = new() { Strokes = Seq(new Stroke(s_ink)) };
        ViewStyle outlined = clear with {
            Text = s_ink,
            Strokes = Seq(new Stroke(DarkroomInterface.Inked(Fraction.Create(0.31f)))),
            Lengths = [(StyleLength.Extent, new Metric.Points(34f)), (StyleLength.Radius, new Metric.Points(5f))],
            States = [(StyleState.Hovered, new ViewStyle { Strokes = Seq(new Stroke(s_ink)) }),
                (StyleState.Pressed, new ViewStyle { Fills = Seq<Material>(new Material.Solid(DarkroomInterface.Inked(Fraction.Create(0.145f)))) })],
        };
        Look dock = Spacing(10f);
        View body = new View.Flex(axis, title.Cons(wide ? sections.Map(static section => section.BoxSizing.Width is Sizing.Fixed ? section
            : new View.Scroll(PhysicalAxis.Vertical, section.Stretched(PhysicalAxis.Horizontal)) {
                BoxSizing = new BoxSizing(DarkroomInterface.Fixed(294f), Sizing.Fill),
            }) : sections)) { Align = UnitPoint.Start, Style = Spacing(wide ? 18f : 5f) }.Stretched(axis.Cross);
        return new View.Flex(PhysicalAxis.Vertical, [
            new View.Scroll(axis, body).Grown(),
            Rule,
            new View.Flex(PhysicalAxis.Horizontal, controls.Map(static control => control.Stretched(PhysicalAxis.Horizontal))) {
                Style = dock with { Rules = dock.Rules.Combine(new StyleSheet([(StyleRole.Button, outlined)])) },
            }.Stretched(PhysicalAxis.Horizontal),
            .. hint.Map<View>(Note).ToSeq()]) {
            Align = UnitPoint.Center,
            Style = new(s_band) {
                Rules = new([
                (s_band, clear with { Lengths = [(StyleLength.Gap, new Metric.Points(8f))] }),
                (StyleRole.ListRow, clear with {
                    Within = [(StyleRole.Well, ViewStyle.Unpainted with { Clip = Clipping.Content, Lengths = [(StyleLength.Radius, new Metric.Points(2f))] })],
                    States = [
                        (StyleState.Chosen, clear with { Within = [(StyleRole.Well, linked)] }),
                        (StyleState.Highlighted, clear with { Within = [(StyleRole.Well, linked)] }),
                        (StyleState.Hovered, clear),
                        (StyleState.Refused, clear with { Text = s_ink, Within = [(StyleRole.Caption, new ViewStyle { Text = s_failure })] }),
                    ],
                }),
                (StyleRole.Button, clear with { Text = s_ink, Lengths = [(StyleLength.Extent, new Metric.Points(25f))] }),
                (StyleRole.Toggle, outlined with { Lengths = [(StyleLength.Extent, new Metric.Points(12f)), (StyleLength.Radius, new Metric.Points(2f))],
                    States = [(StyleState.Chosen, clear with { Strokes = Seq(new Stroke(s_ink)), Text = s_ink })], }),
                (StyleRole.Checkmark, new ViewStyle { Lengths = [(StyleLength.Icon, new Metric.Points(12f))] }),
            ]),
            },
        }.Grown();
    }

    internal static View Heading(string title, string summary, params Seq<View> end)
        => new View.Flex(PhysicalAxis.Horizontal, [
            new View.Flex(PhysicalAxis.Vertical, new View.Text(title) {
                Role = TypeRole.Title, MaxLines = 1, Spoken = Accessible.Derived with { Role = AccessRole.Heading },
            }, Note(summary)) { Style = Spacing(0f) }.Stretched(PhysicalAxis.Horizontal),
            .. end,
        ]) { Align = UnitPoint.Leading };

    internal static View Line(string caption, View value, TypeRole? role = null, float height = 25f) {
        Key label = new Key.Named(caption).Caption();
        return new View.Flex(PhysicalAxis.Horizontal,
            new View.Text(caption) { Key = label, Role = role ?? TypeRole.Label, MaxLines = 1 }.Stretched(PhysicalAxis.Horizontal),
            value.LabelledBy(label)) {
            Align = UnitPoint.Leading,
            BoxSizing = new BoxSizing(Sizing.Fill, Sizing.Content with { Limits = new Limits(Some<Metric>(new Metric.Points(height)), None) }),
        };
    }

    internal static View Section(string caption, Seq<View> rows, Option<View> reading = default)
        => new View.Flex(PhysicalAxis.Vertical, [
            Rule, Line(caption, reading.IfNone(static () => new View.Layers()), TypeRole.Heading, 30f), .. rows,
        ]) { Style = Spacing(0f) }.Stretched(PhysicalAxis.Horizontal);

    internal static View Rule { get; } = DarkroomInterface.Rule(PhysicalAxis.Horizontal);

    internal static Look Spacing(float gap) => new(s_line) {
        Rules = new([(s_line, new ViewStyle { Lengths = [(StyleLength.Gap, new Metric.Points(gap))] })]),
    };

    internal static View.Layers Button(string name, Option<IO<Unit>> run, Option<string> help = default)
        => new(new View.Text(name) { Role = TypeRole.Body, MaxLines = 1 }) {
            Align = UnitPoint.Center,
            Style = new(StyleRole.Button) { States = run.IsSome ? [] : [StyleState.Disabled] },
            Behavior = Behavior.None with { Part = run.Map<Part>(work => new Part.Press(_ => work)), Help = help.Map<View>(Note) },
            Spoken = Accessible.Derived with { Role = AccessRole.Button, Label = name },
        };

    internal static View Setting<T>(string name, T current, Seq<T> choices, Func<T, string> label, Func<T, IO<Unit>> update) where T : notnull {
        Seq<T> options = choices.Add(current).Distinct().Strict();
        Key key = new Key.Named(name);
        Bound<T> selected = Bound.OnCommit(key, name, current, update) with { Domain = new Domain<T>.Offered(options) };
        return Line(name, options.Count is 1 ? new View.Text(label(current)) : new ChoiceField<T>(new Chosen<T>.One(selected)) {
            Form = ControlForm.Menu,
            Face = value => new Item<T>(label(value)),
        });
    }

    internal static Arrangement.List Thumbnails(float width, float height)
        => new() { Thumbnail = Some(new BoxSizing(DarkroomInterface.Fixed(width), DarkroomInterface.Fixed(height))), Separators = true };

    internal static View.Text Note(string text) => new(text) { Role = TypeRole.Note };

    internal static Question<T> Choices<T>(string key, T initial, Seq<T> options, Func<T, Item<T>> face) where T : notnull
        => new(DarkroomWords.Write(LocalText.Culture, key), initial,
            new Group<T>(ChoiceField<T, T>(key, static value => value, static (_, value) => value, options.Distinct(), face))) {
            Accept = Some(DarkroomWords.Write(LocalText.Culture, "Views.Apply")),
        };

    internal static Field<TState, T> ChoiceField<TState, T>(string key, Func<TState, T> read,
        Func<TState, T, TState> write, Seq<T> options, Func<T, Item<T>> face)
        where TState : notnull where T : notnull
        => new(new Property<TState, T>(new Key.Named(key), DarkroomWords.Write(LocalText.Culture, key), value => Some(read(value))) {
            Write = Some<Func<TState, T, Fin<TState>>>((value, choice) => write(value, choice)),
            Domain = _ => new Domain<T>.Offered(options),
        }) { Face = (_, choice) => face(choice), Control = ControlForm.Menu };
}
