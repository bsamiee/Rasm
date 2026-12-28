using System.ComponentModel;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.RhinoCommon.Documents;
using Rasm.Skia;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Navigation;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Panels;
using Rasm.Skia.Styling;

namespace Darkroom;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class PanelLayout {
    private static readonly ColorValue s_ink = new ColorValue.Ink(Ink.Strong);
    private static readonly ColorValue s_failure = new ColorValue.Hue(HueRole.Failed);
    private static readonly StyleRole s_band = new();

    internal static View Stage((PhysicalAxis Axis, float Height) layout, View heading, Seq<View> sections, Seq<View> controls, Option<string> hint = default) {
        (PhysicalAxis axis, float height) = layout;
        bool wide = axis == PhysicalAxis.Horizontal;
        View title = heading with {
            Width = wide ? PanelInterface.Fixed(262f) : Sizing.Fill,
            Height = PanelInterface.Fixed(wide ? 54f : height < 730f ? 47f : 52f),
        };
        ViewStyle clear = ViewStyle.Unpainted with { Lengths = [(LengthProperty.Gap, new StyleLength(0f)), (LengthProperty.Inset, new StyleLength(0f))] };
        ViewStyle linked = new() { Strokes = Seq(new Stroke(s_ink)) };
        ViewStyle outlined = clear with {
            Text = s_ink,
            Strokes = Seq(new Stroke(PanelInterface.Inked(Fraction.Create(0.31f)))),
            Lengths = [(LengthProperty.Extent, new StyleLength(34f)), (LengthProperty.Radius, new StyleLength(5f))],
            States = [(StyleState.Hovered, new ViewStyle { Strokes = Seq(new Stroke(s_ink)) }),
                (StyleState.Pressed, new ViewStyle { Fills = Seq<Paint>(PanelInterface.Inked(Fraction.Create(0.145f))) })],
        };
        View body = new View.Flex(axis, title.Cons(wide ? sections.Map(static section => section.BoxSizing.Width is Sizing.Fixed ? section
            : new View.Scroll(PhysicalAxis.Vertical, section.Stretched(PhysicalAxis.Horizontal)) {
                Width = PanelInterface.Fixed(294f), Height = Sizing.Fill,
            }) : sections)) { Align = UnitPoint.Start, Gap = new StyleLength(wide ? 18f : 5f) }.Stretched(axis.Cross);
        return new View.Flex(PhysicalAxis.Vertical, [
            new View.Scroll(axis, body).Grown(),
            Rule,
            new View.Flex(PhysicalAxis.Horizontal, controls.Map(static control => control.Stretched(PhysicalAxis.Horizontal))) {
                Gap = new StyleLength(10f),
                Style = ElementStyle.None with { Rules = new([(StyleRole.Button, outlined)]) },
            }.Stretched(PhysicalAxis.Horizontal),
            .. hint.Map<View>(Note).ToSeq()]) {
            Align = UnitPoint.Center,
            Style = new(s_band) {
                Rules = new([
                (s_band, clear with { Lengths = [(LengthProperty.Gap, new StyleLength(8f))] }),
                (StyleRole.ListRow, clear with {
                    Within = [(StyleRole.Well, ViewStyle.Unpainted with { Clips = true, Lengths = [(LengthProperty.Radius, new StyleLength(2f))] })],
                    States = [
                        (StyleState.Chosen, clear with { Within = [(StyleRole.Well, linked)] }),
                        (StyleState.Highlighted, clear with { Within = [(StyleRole.Well, linked)] }),
                        (StyleState.Hovered, clear),
                        (StyleState.Refused, clear with { Text = s_ink, Within = [(StyleRole.Caption, new ViewStyle { Text = s_failure })] }),
                    ],
                }),
                (StyleRole.Button, clear with { Text = s_ink, Lengths = [(LengthProperty.Extent, new StyleLength(25f))] }),
                (StyleRole.Toggle, outlined with { Lengths = [(LengthProperty.Extent, new StyleLength(12f)), (LengthProperty.Radius, new StyleLength(2f))],
                    States = [(StyleState.Chosen, clear with { Strokes = Seq(new Stroke(s_ink)), Text = s_ink })], }),
                (StyleRole.Checkmark, new ViewStyle { Lengths = [(LengthProperty.Icon, new StyleLength(12f))] }),
            ]),
            },
        }.Grown();
    }

    internal static View Line(string caption, View value, TypeRole? role = null, float height = 25f) {
        Key label = new Key.Named(caption).Caption();
        return new View.Flex(PhysicalAxis.Horizontal,
            new View.Text(caption) { Key = label, Role = role ?? TypeRole.Label, MaxLines = 1 }.Stretched(PhysicalAxis.Horizontal),
            value.LabelledBy(label)) {
            Align = UnitPoint.Leading,
            Width = Sizing.Fill, Height = Sizing.Content with { Min = new StyleLength(height) },
        };
    }

    internal static View Section(string caption, Seq<View> rows, Seq<View> actions = default, Option<string> summary = default, StyleLength? gap = null)
        => new Disclosure(new Heading(caption) { Role = TypeRole.Heading, Along = PhysicalAxis.Horizontal, Summary = summary, Actions = actions },
            () => new View.Flex(PhysicalAxis.Vertical, rows) { Gap = gap ?? new StyleLength(0f) }.Stretched(PhysicalAxis.Horizontal)) { Divided = true };

    [Description("Two parts of a page under a heading, beside each other where they fit, over actions that stay in sight")]
    internal static View Columns(Option<View> heading, View first, View second, Seq<View> actions, PhysicalAxis axis) {
        Sizing half = Sizing.Fill with { Min = new StyleLength { Controls = 7f } };
        View narrow = Column([.. heading.ToSeq(), first, second], Sizing.Fill);
        View wide = new View.Flex(PhysicalAxis.Vertical, [.. heading.ToSeq(),
            new View.Flex(PhysicalAxis.Horizontal, Column([first], half), Column([second], half)) { Gap = Gap.Group }.Grown()]) { Gap = Gap.Group }.Grown();
        return new View.Flex(PhysicalAxis.Vertical, axis == PhysicalAxis.Vertical ? narrow : new View.Fitted(wide, narrow).Grown(), Rule,
            new View.Flex(PhysicalAxis.Horizontal, actions) { Align = UnitPoint.Center, Gap = Gap.Float, Width = Sizing.Fill }) { Gap = Gap.Row }.Grown();

        static View Column(Seq<View> children, Sizing width)
            => new View.Scroll(PhysicalAxis.Vertical, new View.Flex(PhysicalAxis.Vertical, children) { Gap = Gap.Group }) { Width = width, Height = Sizing.Fill };
    }

    internal static View Rule { get; } = PanelInterface.Rule(PhysicalAxis.Horizontal);

    internal static View Button(string name, Fin<IO<Unit>> run, Option<string> help = default, Option<Icon> icon = default)
        => (Row.Run<Unit>(name, _ => run) with { Help = help }).Styled(icon: icon).Button(icon.Map(static _ => LabelPresentation.IconOnly));

    internal static View Setting<T>(string name, T current, Seq<T> choices, Func<T, string> label, Func<T, IO<Unit>> update) where T : notnull {
        Seq<T> options = choices.Add(current).Distinct().Strict();
        Key key = new Key.Named(name);
        Bound<T> selected = Bound.OnCommit(key, name, current, update) with { Domain = new Domain<T>.Offered(options) };
        return Line(name, options.Count is 1 ? new View.Text(label(current)) : new ChoiceField<T>(selected) {
            Kind = ControlKind.Menu,
            Face = value => new Item<T>(label(value)),
        });
    }

    internal static Seq<View> Settings<T>(T held, Seq<Property<T>> settings, Key owner, Messages words, QuantityFormat format,
        Option<Func<string, Func<T, Fin<T>>, IO<Unit>>> write) where T : notnull => Settings(held, settings.Map(static setting => Row.Of(setting)), owner, words, format, write);

    [Description("One line for each setting of a value, named by the words. Without a write they can only be read")]
    internal static Seq<View> Settings<T>(T held, Seq<Field<T>> settings, Key owner, Messages words, QuantityFormat format,
        Option<Func<string, Func<T, Fin<T>>, IO<Unit>>> write) where T : notnull {
        Snapshot<T> state = new(Seq(held), (setting, edit) => write.Filter(_ => edit.Phase == EditPhase.Commit || edit.Phase == EditPhase.Step)
            .Traverse(change => change(setting.Name, edit.Change)).As().Map(static _ => unit)) {
            Format = format, Locked = write.IsSome ? [] : [new Key.Path([])],
        };
        StateScope<T, T> scope = StateScope.Localized<T>(words, format.Culture) with { Key = owner };
        return settings.Map(setting => {
            Field<T> field = setting.Under(scope).Styled(control: setting.Property.Shape switch {
                StateShape.Value { Notation: var notation } when notation.IsSome || setting.Property.Measure(held).Exists(static scale => !double.IsFinite(scale.High)) => Some(ControlKind.Scrub),
                StateShape.Choice or StateShape.Cases or StateShape.Maybe => Some(ControlKind.Menu),
                StateShape.Value or StateShape.Record or StateShape.Sequence or StateShape.Mapping => None,
            });
            return Line(field.Property.Name, Form.Control(field, state));
        }).Strict();
    }

    internal static Arrangement.List Thumbnails(float width, float height)
        => new() { Thumbnail = Some(new BoxSizing(PanelInterface.Fixed(width), PanelInterface.Fixed(height))), Separators = true };

    internal static View.Text Note(string text) => new(text) { Role = TypeRole.Note };

    internal static Question<T> Choices<T>(string key, T initial, Seq<T> options, Func<T, Item<T>> face) where T : notnull
        => new(Wording.Write(LocalText.Culture, key), initial,
            new Group<T>(ChoiceField<T, T>(key, static value => value, static (_, value) => value, options.Distinct(), face))) {
            Accept = Some(Wording.Write(LocalText.Culture, "Views.Apply")),
        };

    internal static Field<TState, T> ChoiceField<TState, T>(string key, Func<TState, T> read,
        Func<TState, T, TState> write, Seq<T> options, Func<T, Item<T>> face)
        where TState : notnull where T : notnull
        => new Field<TState, T>(new Property<TState, T>(new Key.Named(key), Wording.Write(LocalText.Culture, key), value => Some(read(value))) {
            Write = Some<Func<TState, T, Fin<TState>>>((value, choice) => write(value, choice)),
            Domain = _ => new Domain<T>.Offered(options),
        }) { Face = (_, choice) => face(choice) }.Styled(control: ControlKind.Menu);
}
