using System.Globalization;
using Rasm.UI.Accessibility;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Media;
using Rasm.UI.Parts;
using Rasm.UI.Styling;
using Rasm.UI.Typography;
using SkiaSharp;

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
        Part.Choose choose = new(keys, None) {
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

public sealed record ShortcutField(Bound<Shortcut> Value) : View.Component {
    public override View Drawn(Context context)
        => new View.Stack(PhysicalAxis.Horizontal, Value.Value.Map(static chord => (View)new View.Text(chord.Spelled) { Role = TypeRole.Code, Style = new(StyleRole.Keycap) }).IfNone(Reading.Dash)) {
            Align = UnitPoint.Center,
            Style = new(StyleRole.Field) { States = Reading.Marks(Value).Union(Value.Settable ? [] : [StyleState.Disabled]) },
            Sizing = BoxSizing.Content with { Width = Sizing.Fill },
            Behavior = Behavior.None with {
                Part = Value.Settable
                    ? Some<Part>(new Part.Chord(Value with {
                        Edited = edit => Value.Edited(edit with {
                            Change = held => edit.Change(held).Map(chord => (held, chord) switch {
                                (Shortcut.Held, Shortcut.Pressed { Key: var key, Modifiers: var modifiers }) => new Shortcut.Held(key) { Modifiers = modifiers },
                                (Shortcut.Held or Shortcut.Pressed, Shortcut.Held or Shortcut.Pressed) => chord,
                            }),
                        }),
                    }))
                    : None,
            },
            Spoken = Accessible.Derived with {
                Role = AccessRole.TextBox,
                Label = Value.Name,
                Help = Value.Help,
                Value = Value.Value.Map(static chord => (AccessValue)new AccessValue.Text(chord.Spelled)),
            },
        };
}

public sealed record FileField<T>(Bound<T> Value) : View.Component where T : notnull {
    public ControlForm Form { get; init; } = ControlForm.Entry;
    public Option<Func<SKRect, IO<Option<T>>>> Pick { get; init; }
    public Option<Func<T, string>> Named { get; init; }

    // --- [DRAWING]

    public override View Drawn(Context context) {
        Option<Paths<T>> paths = Paths<T>.Derived;
        Func<T, string> named = Named.IfNone(() => paths.Map<Func<T, string>>(static held => held.Read).IfNone(static () => static value => Item<T>.Named(unit, value).Name));
        FileRules rules = Value.Domain switch {
            Domain<T>.File { Rules: var held } => held,
            Domain<T>.Any or Domain<T>.Measured or Domain<T>.Offered or Domain<T>.Text => new FileRules(typeof(T).IsAssignableTo(typeof(DirectoryInfo)) ? FileChoice.Folder : FileChoice.Open),
        };
        Option<Part> picker = Pick.Map<Part>(pick => new Part.Press(frame => pick(frame).Bind(picked => picked.Match(
                Some: value => Value.Write(EditPhase.Commit, value),
                None: static () => IO.pure(unit)))))
            || paths.Map<Part>(held => new Part.Browse(rules, Value.Value.Map(held.Read), chosen => IO.lift(held.Written(chosen)).Bind(value => Value.Write(EditPhase.Commit, value))));
        View shown = paths.Match(
            Some: held => new TextField(Controls.Form.Focused(Value, Value.Key, Value.Name,
                value => Some(Form == ControlForm.Path ? held.Read(value) : Path.GetFileName(Path.TrimEndingDirectorySeparator(held.Read(value)))),
                (_, typed) => held.Written(typed))),
            None: () => Value.Value.Map(value => (View)new View.Text(named(value)) { Role = TypeRole.Body, Layout = new() { MaxLines = 1, Truncation = Fraction.Half } }).IfNone(Reading.Dash));
        return new View.Stack(PhysicalAxis.Horizontal,
            Seq(shown with { Sizing = shown.Sizing with { Width = Sizing.Fill } })
            + picker.Filter(_ => Value.Settable).Map(part => (View)new View.Stack(PhysicalAxis.Horizontal, new View.Layers { Style = new(StyleRole.Overflow) }) {
                Style = new(StyleRole.Button),
                Behavior = Behavior.None with { Part = part },
                Spoken = Accessible.Derived with { Role = AccessRole.Button, Label = Value.Name },
            }).ToSeq()) {
            Align = UnitPoint.Center,
            Style = new(StyleRole.Field) { States = Reading.Marks(Value) },
            Sizing = BoxSizing.Content with { Width = Sizing.Fill },
            Behavior = Behavior.None with {
                Drop = paths.Filter(_ => Value.Settable).Map(held => new Drop((transfer, _, _) => (transfer switch {
                    Transfer.Files { Entries: [var entry, ..] } => held.Written(entry.FullName),
                    Transfer.Text { Value: var text } => held.Written(text.Trim()),
                    Transfer.Files files => Fault.Of(UIReason.Missing, files),
                    Transfer.Keys or Transfer.Color => Fault.Of(UIReason.Unfit, transfer),
                }).Map(value => Value.Write(EditPhase.Commit, value)))),
            },
            Spoken = Accessible.Derived with { Label = Value.Name, Help = Value.Help, Value = Value.Value.Map(value => (AccessValue)new AccessValue.Text(named(value))) },
        };
    }
}

public sealed record Search(Seq<string> Terms) {

    // --- [STATE]

    private const CompareOptions Folded = CompareOptions.IgnoreCase | CompareOptions.IgnoreNonSpace;

    public static Search Everything { get; } = new(Seq<string>());

    public static Search Of(string pattern) => new(toSeq(pattern.Split('*', StringSplitOptions.RemoveEmptyEntries)));

    // --- [MATCHING]

    public bool Matches(string text, CultureInfo culture) => Hits(text, culture).IsSome;

    public Seq<Span> Marked(string text, CultureInfo culture) => Marked(text, [text], [], culture);

    internal Seq<Span> Marked(string text, Seq<Span> runs, Seq<(System.Range At, Option<StyleRole> Role, HashSet<StyleState> States)> under, CultureInfo culture)
        => (under + Hits(text, culture).IfNone([]).Map(static hit => (At: hit, Role: Some(StyleRole.Mark), States: HashSet<StyleState>()))).Strict() switch {
            { IsEmpty: true } => runs.Filter(static run => run.Text.Length > 0),
            var marks => Overlaid(Span.Cut(runs, marks.Bind(static mark => Seq(mark.At.Start.Value, mark.At.End.Value))).Strict(), marks),
        };

    private static Seq<Span> Overlaid(Seq<Span> pieces, Seq<(System.Range At, Option<StyleRole> Role, HashSet<StyleState> States)> marks)
        => pieces.Zip(pieces.Scan(0, static (at, piece) => at + piece.Text.Length), (piece, at) => marks
            .Filter(mark => mark.At.Start.Value <= at && mark.At.End.Value >= at + piece.Text.Length)
            .Fold(piece, static (held, mark) => held with { Role = mark.Role | held.Role, States = held.States.Union(mark.States) }));

    private Option<Seq<System.Range>> Hits(string text, CultureInfo culture)
        => Terms.FoldM(Seq<System.Range>(), (hits, term) => Located(hits.Last.Map(static hit => hit.End.Value).IfNone(0), text, culture, term).Map(hit => hits.Add(hit))).As();

    private static Option<System.Range> Located(int from, string text, CultureInfo culture, string term)
        => culture.CompareInfo.IndexOf(text.AsSpan(from), term.AsSpan(), Folded, out int length) switch {
            >= 0 and var index => Some((from + index)..(from + index + length)),
            _ => None,
        };
}

internal sealed record Paths<T>(Func<T, string> Read, Func<string, Fin<T>> Written) where T : notnull {
    internal static Option<Paths<T>> Derived { get; } = Erased(typeof(T)).Map(static erased => new Paths<T>(
        value => erased.Read(value),
        path => erased.Written(path).Bind(static made => made is T typed ? FinSucc(typed) : Fault.Of(UIReason.Derived, made))));

    private static Option<(Func<object, string> Read, Func<string, Fin<object>> Written)> Erased(Type type)
        => type switch {
            var text when text == typeof(string) => Some((Read: (Func<object, string>)(static held => (string)held), Written: (Func<string, Fin<object>>)(static path => FinSucc<object>(path)))),
            var file when file == typeof(FileInfo) => Some((Read: (Func<object, string>)(static held => ((FileInfo)held).FullName), Written: (Func<string, Fin<object>>)(static path => Found(() => new FileInfo(path), path)))),
            var folder when folder == typeof(DirectoryInfo) => Some((Read: (Func<object, string>)(static held => ((DirectoryInfo)held).FullName), Written: (Func<string, Fin<object>>)(static path => Found(() => new DirectoryInfo(path), path)))),
            var wrapped when wrapped.IsAssignableTo(typeof(Thinktecture.IConvertible<string>))
                => StateShape.Factored(wrapped, typeof(string)).Map(static validate => (
                    Read: (Func<object, string>)(static held => ((Thinktecture.IConvertible<string>)held).ToValue()),
                    Written: (Func<string, Fin<object>>)(path => validate(path).ToFin(Fault.Of(UIReason.Unreadable, path))))),
            _ => None,
        };

    private static Fin<object> Found(Func<FileSystemInfo> made, string path) => Try.lift(made).Run().Map(static object (held) => held).MapFail(error => Fault.Of(UIReason.Unreadable, path, inner: error));
}
