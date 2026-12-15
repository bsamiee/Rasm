using System.Globalization;
using Rasm.UI.Accessibility;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Media;
using Rasm.UI.Parts;
using Rasm.UI.Styling;

namespace Rasm.UI.Controls;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record TextField(Bound<string> Value) : View.Component {
    private static readonly StyleSheet s_masked = new(HashMap((StyleRole.Field, new ViewStyle { Face = new() { Replacement = '•' } })));

    public ControlForm Form { get; init; } = ControlForm.Entry;
    public Option<Icon> Glyph { get; init; }
    public bool Clears { get; init; }

    // --- [DRAWING]

    public override View Drawn(Context context) {
        TextRules stated = Value.Domain switch {
            Domain<string>.Text { Rules: var held } => held,
            Domain<string>.Any or Domain<string>.Measured or Domain<string>.Offered or Domain<string>.File => new TextRules(),
        };
        ControlForm form = Form == ControlForm.Entry
            ? Seq((Holds: stated.Secret, Form: ControlForm.Secret), (Holds: stated.Language.IsSome, Form: ControlForm.Code), (Holds: stated.Lines > 1, Form: ControlForm.Paragraph))
                .Find(static row => row.Holds).Map(static row => row.Form).IfNone(ControlForm.Entry)
            : Form;
        bool secret = stated.Secret || form == ControlForm.Secret;
        bool search = form == ControlForm.Search;
        TextRules rules = stated with { Secret = secret };
        string text = Value.Value.IfNone("");
        IO<Unit> cleared = Value.Write(EditPhase.Commit, "");
        return new View.Stack(PhysicalAxis.Horizontal,
            (Glyph.Map(static icon => (View)new View.Glyph(icon)) || (search ? Some<View>(new View.Layers { Style = new(StyleRole.Magnifier) }) : None)).ToSeq()
            + Seq<View>(new View.Text(text) {
                Role = form == ControlForm.Code ? TypeRole.Code : TypeRole.Body,
                Layout = new() { MaxLines = form == ControlForm.Paragraph || form == ControlForm.Code ? Some(rules.Lines) : Some(1), Placeholder = rules.Placeholder },
                Sizing = BoxSizing.Content with { Width = Sizing.Fill },
                Behavior = Behavior.None with { Part = Value.Settable ? Some<Part>(new Part.Enter(Value, rules)) : None },
            })
            + ((Clears || search) && text.Length > 0 && Value.Settable
                ? Seq<View>(new View.Layers {
                    Style = new(StyleRole.Dismiss),
                    Behavior = Behavior.None with { Part = new Part.Press(_ => cleared) { Delete = Some(cleared) } },
                    Spoken = Accessible.Derived with { Role = AccessRole.Button },
                })
                : [])) {
            Align = UnitPoint.Center,
            Style = new(StyleRole.Field) { States = Reading.Marks(Value).Union(Value.Settable ? [] : [StyleState.Disabled]), Rules = secret ? s_masked : StyleSheet.Empty },
            Sizing = BoxSizing.Content with { Width = Sizing.Fill },
            Behavior = Behavior.None with {
                Lift = secret ? None : Some(Lift.Text(_ => Value.Value)),
                Drop = Value.Settable ? Some(Drop.Of<Transfer.Text>((dropped, _, _) => Value.Write(EditPhase.Commit, dropped.Value))) : None,
            },
            Spoken = Accessible.Derived with {
                Role = AccessRole.TextBox,
                Label = Value.Name,
                Help = Value.Help || rules.Placeholder,
                Value = secret ? None : Value.Value.Map(static held => (AccessValue)new AccessValue.Text(held)),
            },
        };
    }
}

public sealed record Tokens<T>(Bound<Seq<T>> Value) : View.Component where T : notnull {
    public Option<Seq<T>> Offered { get; init; }
    public Func<T, Item<T>> Face { get; init; } = static value => Item<T>.Named(unit, value);

    // --- [DRAWING]

    public override View Drawn(Context context) {
        Seq<T> items = Value.Value.IfNone([]);
        Seq<Key> keys = items.Map((_, index) => new Key.Ordinal((uint)index).Under(Value.Key)).Strict();
        HashMap<Key, T> valued = toHashMap(keys.Zip(items));
        Seq<T> offered = Offered.IfNone(static () => StateShape.Of<T>() switch {
            StateShape.Choice { Items: var held } => held.Choose(static item => item.Item is T value ? Some(value) : None),
            StateShape.Cases { Instances: var held } => held.Choose(static item => item is T value ? Some(value) : None),
            StateShape.Value or StateShape.Record or StateShape.Sequence or StateShape.Optional => [],
        });
        Part.Choose choose = new(keys, new Bound<Selection>(Value.Key, Value.Name, Some(Selection.Unselected), static _ => unitIO)) {
            Order = Value.Settable ? Some(Form.Focused(Value, Value.Key, Value.Name, _ => Some(keys), (_, order) => FinSucc(order.Choose(valued.Find)))) : None,
            Ordered = Value.Settable,
            Removable = Value.Settable,
        };
        return new View.Stack(PhysicalAxis.Horizontal,
            Seq(choose.Drawn(member => new View.Stack(PhysicalAxis.Horizontal, items.Zip(keys).Map(pair => member(Chip(pair.First, pair.Second, items, keys), pair.Second))) { Wraps = true, Gap = Gap.Row }))
            + (Value.Settable ? Seq(new TextField(Entry(items, offered, context.Format.Culture)).WithState(StyleState.Borderless)) : [])) {
            Wraps = true,
            Gap = Gap.Row,
            Style = new(StyleRole.Field) { States = Reading.Marks(Value) },
            Sizing = BoxSizing.Content with { Width = Sizing.Fill },
            Spoken = Accessible.Derived with { Role = AccessRole.List, Label = Value.Name, Help = Value.Help },
        };
    }

    private View Chip(T item, Key key, Seq<T> items, Seq<Key> keys) {
        Item<T> face = Face(item);
        return new View.Stack(PhysicalAxis.Horizontal,
            face.Icon.Map(static icon => (View)new View.Glyph(icon)).ToSeq()
            + Seq<View>(new View.Text(face.Name) { Role = TypeRole.Body, Layout = new() { MaxLines = 1 } })
            + (Value.Settable
                ? Seq<View>(new View.Layers {
                    Style = new(StyleRole.Dismiss),
                    Behavior = Behavior.None with { Part = new Part.Press(_ => Value.Write(EditPhase.Commit, keys.Zip(items).Filter(pair => pair.First != key).Map(static pair => pair.Second))) },
                    Spoken = Accessible.Derived with { Role = AccessRole.Button },
                })
                : [])) {
            Align = UnitPoint.Center,
            Style = new(StyleRole.Chip),
            Spoken = Accessible.Derived with { Label = face.Name, Help = face.Note },
        };
    }

    private Bound<string> Entry(Seq<T> items, Seq<T> offered, CultureInfo culture)
        => new(new Key.Named(nameof(Offered)).Under(Value.Key), Value.Name, Some(""), edit => when(edit.Phase == EditPhase.Commit, IO.lift(() =>
                from typed in edit.Change("")
                from item in (offered.Find(held => culture.CompareInfo.Compare(Face(held).Name, typed, CompareOptions.IgnoreCase) == 0) || (typed is T text ? Some(text) : None))
                    .ToFin(Fault.Of(UIReason.Missing, typed))
                select items.Add(item))
            .Bind(next => Value.Write(EditPhase.Commit, next))).As()) {
            Settable = Value.Settable,
            Domain = new Domain<string>.Text(new TextRules {
                Suggestions = offered.Filter(held => !items.Exists(chosen => chosen.Equals(held))).Map(held => Face(held).Name)
                    + Value.Domain switch {
                        Domain<Seq<T>>.Text { Rules.Suggestions: var suggested } => suggested,
                        Domain<Seq<T>>.Any or Domain<Seq<T>>.Measured or Domain<Seq<T>>.Offered or Domain<Seq<T>>.File => [],
                    },
            }),
        };
}
