using System.Globalization;
using Rasm.UI.Accessibility;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Values;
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
    public Option<Icon> Icon { get; init; }
    public bool Clears { get; init; }
    public Option<Bound<TextSelection>> Selection { get; init; }
    public Option<Func<string, IO<Unit>>> Submitted { get; init; }
    public Option<Func<string, Option<string>, Fin<string>>> Confirm { get; init; }
    public bool PreserveOnBlur { get; init; }
    internal Option<Func<Option<Error>>> Refusal { get; init; }

    // --- [DRAWING]

    public override View Drawn(Context context) {
        Option<Error> refusal = Refusal.Bind(static read => read()) || Value.Refused;
        TextRules stated = Value.Domain switch {
            Domain<string>.Text { Rules: var held } => held,
            Domain<string>.Any or Domain<string>.Measured or Domain<string>.Offered or Domain<string>.File => new TextRules(),
        };
        ControlForm form = Form == ControlForm.Entry
            ? Seq((Holds: stated.Secret, Form: ControlForm.Secret), (Holds: stated.Language.IsSome, Form: ControlForm.Code), (Holds: stated.Lines > 1, Form: ControlForm.Paragraph))
                .Find(static row => row.Holds).Map(static row => row.Form).IfNone(ControlForm.Entry)
            : Form;
        bool secret = Masked(Value.Domain, Some(form));
        bool search = form == ControlForm.Search;
        bool multiLine = form == ControlForm.Paragraph || form == ControlForm.Code;
        TextRules rules = stated with { Secret = secret, Lines = multiLine ? int.Max(2, stated.Lines) : 1 };
        string currentText = Value.Value.IfNone("");
        Seq<string> matchingSuggestions = !secret && Value.Settable && !rules.Suggestions.IsEmpty
            ? rules.Suggestions.Filter(suggestion => currentText.Length is 0
                || context.Format.Culture.CompareInfo.IndexOf(suggestion, currentText, CompareOptions.IgnoreCase | CompareOptions.IgnoreNonSpace) >= 0)
                .Filter(suggestion => !string.Equals(suggestion, currentText, StringComparison.Ordinal))
                .Take(8).Strict()
            : [];
        Option<Part> part = Value.Settable
            ? Some<Part>(new Part.Enter(Value, rules) {
                Selection = Selection,
                Submitted = Submitted,
                Confirm = Confirm,
                PreserveOnBlur = PreserveOnBlur || search,
            })
            : !secret
                ? Some<Part>(new Part.Select(Selection.IfNone(() => new Bound<TextSelection>(
                    new Key.Named("Selection").Under(Value.Key),
                    Value.Name,
                    Some(new TextSelection(currentText, 0, 0)),
                    static _ => unitIO))) { Secret = false })
                : None;
        Key clearKey = new Key.Named("Clear").Under(Value.Key);
        Key suggestKey = new Key.Named("Suggestions").Under(Value.Key);
        View textNode = new Text(Value.Value.Map(static text => new Span(text)).ToSeq()) {
            Key = Value.Key,
            Role = form == ControlForm.Code ? TypeRole.Code : TypeRole.Body,
            MaxLines = multiLine ? Some(rules.Lines) : Some(1),
            Placeholder = Value.Mixed ? rules.Placeholder | Some("—") : rules.Placeholder,
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            Behavior = Behavior.None with { Part = part },
            Spoken = Accessible.Derived with {
                Role = AccessRole.TextBox,
                Label = Value.Name,
                Help = refusal.Map(static error => error.Message) || Value.Help || rules.Placeholder,
                Value = secret ? None : Value.Value.Map(static held => (AccessValue)new AccessValue.Text(held)),
                Text = new AccessText {
                    Editable = Value.Settable,
                    ReadOnly = !Value.Settable,
                    MultiLine = multiLine,
                    Secret = secret,
                    Placeholder = rules.Placeholder,
                    MaxLength = rules.Length,
                    Invalid = refusal.IsSome,
                },
                Validation = refusal.Map(static error => new AccessValidation(Invalid: true) { Message = error.Message }),
            },
        };
        Option<View> suggestionPicker = !matchingSuggestions.IsEmpty
            ? Some<View>(new Opening(
                new Layers {
                    Key = suggestKey,
                    Style = new(StyleRole.Chevron) { States = [StyleState.Chosen] },
                    Spoken = Accessible.Derived with { Role = AccessRole.PopUpButton, Label = Value.Name },
                },
                new Lazy<View>(() => new Flex(PhysicalAxis.Vertical, matchingSuggestions.Map((suggestion, index) => (View)new Flex(PhysicalAxis.Horizontal,
                    new Text(suggestion) { Role = TypeRole.Body, MaxLines = 1 }) {
                    Key = new Key.Ordinal((uint)index).Under(suggestKey),
                    Style = new(StyleRole.ListRow),
                    Behavior = Behavior.None with {
                        Part = new Part.Press(_ => Value.Write(EditPhase.Commit, suggestion) >> Submitted.Map(submit => submit(suggestion)).IfNone(unitIO)),
                    },
                    Spoken = Accessible.Derived with { Role = AccessRole.MenuItem, Label = suggestion },
                })) {
                    Style = new(StyleRole.Menu),
                    Spoken = Accessible.Derived with { Role = AccessRole.Menu, Label = Value.Name },
                })) {
                Trigger = new Trigger.Press(),
            })
            : None;
        return new Flex(PhysicalAxis.Horizontal,
            (Icon.Map(static icon => (View)new Glyph(icon)) || (search ? Some<View>(new Layers { Style = new(StyleRole.Magnifier) }) : None)).ToSeq()
            + Seq(textNode)
            + suggestionPicker.ToSeq()
            + ((Clears || search) && Value.Value.Exists(static held => held.Length > 0) && Value.Settable
                ? Seq(Controls.Form.Dismiss(Value.Write(EditPhase.Commit, "")) with { Key = clearKey })
                : [])) {
            Align = UnitPoint.Center,
            Style = new(StyleRole.Field) {
                States = (Value with { Refused = refusal }).Marks.Union(Value.Settable ? [] : [StyleState.Disabled]),
                Rules = secret ? s_masked : StyleSheet.Empty,
            },
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            Behavior = Behavior.None with {
                Help = refusal.Map<View>(static error => new Text(error.Message)),
                Lift = secret ? None : Some(Lift.Text(_ => Value.Value)),
                Drop = Value.Settable ? Some(Drop.Of<Transfer.Text>((dropped, _, _) => Value.Write(EditPhase.Commit, TextEditorState.Normalize(dropped.Value, rules)))) : None,
            },
        };
    }

    internal static bool Masked<T>(Domain<T> domain, Option<ControlForm> form) where T : notnull
        => domain is Domain<T>.Text { Rules.Secret: true } || form.Exists(static held => held == ControlForm.Secret);
}

public sealed record Tokens<T>(Bound<Seq<T>> Value) : View.Component where T : notnull {
    public Option<Seq<T>> Offered { get; init; }
    public Func<T, Item<T>> Face { get; init; } = static value => Item.Named(unit, value);

    // --- [DRAWING]

    public override View Drawn(Context context) => (this with { Face = value => Face(value).In(context.Format.Culture) }).Laid(context);

    private Flex Laid(Context context) {
        Seq<T> items = Value.Value.IfNone([]);
        Seq<Key> keys = items.Map((_, index) => new Key.Ordinal((uint)index).Under(Value.Key)).Strict();
        HashMap<Key, T> valued = toHashMap(keys.Zip(items));
        Seq<T> offered = Offered.IfNone(static () => StateShape.Of<T>() switch {
            StateShape.Choice { Items: var held } => toSeq(held.Map(static item => item.Item).OfType<T>()),
            StateShape.Cases { Instances: var held } => toSeq(held.OfType<T>()),
            StateShape.Value or StateShape.Record or StateShape.Sequence or StateShape.Mapping or StateShape.Maybe => [],
        });
        Part.Choose choose = new(keys) {
            Order = Value.Settable ? Some(Value.Focused(_ => Some(keys), (_, order) => order.Choose(valued.Find))) : None,
            Ordered = Value.Settable,
            Removable = Value.Settable,
        };
        return new Flex(PhysicalAxis.Horizontal,
            Seq(choose.Drawn(member => new Flex(PhysicalAxis.Horizontal, items.Map((item, index) =>
                member(Chip(item, index), keys[index]))) { Wraps = true, Gap = Gap.Row }))
            + (Value.Settable ? Seq(new TextField(Entry(items, offered, context.Format.Culture)).WithState(StyleState.Borderless)) : [])) {
            Wraps = true,
            Gap = Gap.Row,
            Style = new(StyleRole.Field) { States = Value.Marks },
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            Spoken = Accessible.Derived with { Role = AccessRole.List, Label = Value.Name, Help = Value.Help },
        };
    }

    private Flex Chip(T item, int index) {
        Item<T> face = Face(item);
        return new(PhysicalAxis.Horizontal,
            face.Icon.Map(static icon => (View)new Glyph(icon)).ToSeq()
            + Seq<View>(new Text(face.Name) { Role = TypeRole.Body, MaxLines = 1 })
            + (Value.Settable
                ? Seq(Form.Dismiss(Value.Edited(new Edit<Seq<T>>(EditPhase.Commit, held => held.Take(index) + held.Skip(index + 1)))) with {
                    Key = new Key.Named("Remove").Under(new Key.Ordinal((uint)index).Under(Value.Key)),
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
                from item in (offered.Find(held => culture.CompareInfo.Compare(Face(held).Name, typed, CompareOptions.IgnoreCase) is 0) || (typed is T text ? Some(text) : None))
                    .ToFin(Fault.Of(UIReason.Missing, typed))
                select items.Add(item))
            .Bind(next => Value.Write(EditPhase.Commit, next))).As()) {
            Settable = Value.Settable,
            Domain = new Domain<string>.Text(new TextRules {
                Suggestions = offered.Filter(held => !items.Exists(chosen => chosen.Equals(held))).Map(held => Face(held).Name)
                    + Value.Domain switch {
                        Domain<Seq<T>>.Text { Rules: var rules } => rules.Suggestions,
                        Domain<Seq<T>>.Any or Domain<Seq<T>>.Measured or Domain<Seq<T>>.Offered or Domain<Seq<T>>.File => [],
                    },
            }),
        };
}

public sealed record ShortcutField(Bound<Shortcut> Value) : View.Component {
    public override View Drawn(Context context)
        => new Flex(PhysicalAxis.Horizontal, Value.Value.Map(static chord =>
            (View)new Text(chord.Spelled) { Role = TypeRole.Code, Style = new(StyleRole.Keycap) }).IfNone(Bound.Blank)) {
            Align = UnitPoint.Center,
            Style = new(StyleRole.Field) { States = Value.Marks.Union(Value.Settable ? [] : [StyleState.Disabled]) },
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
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
        Func<T, string> named = Named.IfNone(() => paths.Map(static held => held.Read).IfNone(static () => static value => Item.Named(unit, value).Name));
        FileRules rules = Value.Domain switch {
            Domain<T>.File { Rules: var held } => held,
            Domain<T>.Any or Domain<T>.Measured or Domain<T>.Offered or Domain<T>.Text =>
                new FileRules(typeof(T).IsAssignableTo(typeof(DirectoryInfo)) ? FileChoice.Folder : FileChoice.Open),
        };
        Option<Part> picker = Pick.Map<Part>(pick => new Part.Press(frame => pick(frame).Bind(picked => picked.Match(
                Some: value => Value.Write(EditPhase.Commit, value),
                None: static () => IO.pure(unit)))))
            || paths.Map<Part>(held => new Part.Browse(rules, Value.Value.Map(held.Read), chosen =>
                IO.lift(held.Written(chosen)).Bind(value => Value.Write(EditPhase.Commit, value))));
        View shown = paths.Match(
            Some: held => new TextField(Form == ControlForm.Path
                ? Value.Focused(value => Some(held.Read(value)), (_, typed) => held.Written(typed))
                : Value.Focused(value => Some(Path.GetFileName(Path.TrimEndingDirectorySeparator(held.Read(value)))),
                    (value, typed) => held.Written(Optional(Path.GetDirectoryName(Path.TrimEndingDirectorySeparator(held.Read(value))))
                        .Map(parent => Path.Combine(parent, typed)).IfNone(typed)))),
            None: () => Value.Value.Map(value => (View)new Text(named(value)) { Role = TypeRole.Body, MaxLines = 1, Truncation = Fraction.Half }).IfNone(Bound.Blank));
        return new Flex(PhysicalAxis.Horizontal,
            Seq(shown with { BoxSizing = shown.BoxSizing with { Width = Sizing.Fill } })
            + picker.Filter(_ => Value.Settable).Map(part => (View)new Flex(PhysicalAxis.Horizontal, new Layers { Style = new(StyleRole.Overflow) }) {
                Key = new Key.Named("Browse").Under(Value.Key),
                Style = new(StyleRole.Button),
                Behavior = Behavior.None with { Part = part },
                Spoken = Accessible.Derived with { Role = AccessRole.Button, Label = Value.Name },
            }).ToSeq()) {
            Align = UnitPoint.Center,
            Style = new(StyleRole.Field) { States = Value.Marks },
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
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

    public static Search Everything { get; } = new(Seq<string>());

    public static Search Of(string pattern) => new(toSeq(pattern.Split('*', StringSplitOptions.RemoveEmptyEntries)));

    // --- [MATCHING]

    public bool Matches(string text, CultureInfo culture) => Hits(text, culture).IsSome;

    internal bool Matches<T>(Item<T> item, CultureInfo culture) where T : notnull
        => Terms.IsEmpty || (item.Name.Cons(item.Note.ToSeq()) + item.Terms + item.Section.ToSeq()).Exists(term => Matches(term, culture));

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
        => culture.CompareInfo.IndexOf(text.AsSpan(from), term.AsSpan(), CompareOptions.IgnoreCase | CompareOptions.IgnoreNonSpace, out int length) switch {
            >= 0 and var index => Some((from + index)..(from + index + length)),
            _ => None,
        };
}

internal sealed record Paths<T>(Func<T, string> Read, Func<string, Fin<T>> Written) where T : notnull {
    internal static Option<Paths<T>> Derived { get; } = Seq<object>(
            new Paths<string>(static held => held, static path => path),
            new Paths<FileInfo>(static held => held.FullName, static path => Found(() => new FileInfo(path), path)),
            new Paths<DirectoryInfo>(static held => held.FullName, static path => Found(() => new DirectoryInfo(path), path)))
        .Choose(static held => held is Paths<T> typed ? Some(typed) : None)
        .Head || StateShape.Keys<T, string>().Map(static form => new Paths<T>(form.ToKey, form.FromKey));

    private static Fin<TPath> Found<TPath>(Func<TPath> made, string path) where TPath : FileSystemInfo => Try.lift(made).Run().MapFail(error => Fault.Of(UIReason.Unreadable, path, inner: error));
}
