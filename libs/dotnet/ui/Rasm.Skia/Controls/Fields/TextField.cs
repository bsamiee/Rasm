using System.Globalization;
using System.Text;
using LanguageExt.ClassInstances;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Parts;
using Rasm.Skia.Styling;
using Rasm.Skia.Typography;
using SkiaSharp;

namespace Rasm.Skia.Controls.Fields;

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

    // --- [DRAWING]

    public override View Drawn(Context context) {
        QuantityFormat format = Value.Formatted(context.Format);
        TextRules stated = Value.Domain switch {
            Domain<string>.Text { Rules: var held } => held,
            Domain<string>.Any or Domain<string>.Measured or Domain<string>.Offered or Domain<string>.File => new TextRules(),
        };
        ControlForm form = Form != ControlForm.Entry ? Form : stated switch {
            { Secret: true } => ControlForm.Secret,
            { Language.IsSome: true } => ControlForm.Code,
            { Lines: > 1 } => ControlForm.Paragraph,
            _ => ControlForm.Entry,
        };
        bool secret = Masked(Value.Domain, Some(form));
        bool search = form == ControlForm.Search;
        bool multiLine = form == ControlForm.Paragraph || form == ControlForm.Code;
        TextRules rules = stated with { Secret = secret, Lines = multiLine ? int.Max(2, stated.Lines) : 1 };
        Part.Enter editor = new(Value, rules) {
            Selection = Selection,
            Submitted = Submitted,
            Confirm = Confirm,
            PreserveOnBlur = PreserveOnBlur || search,
        };

        IO<Unit> Apply(string committed) => Value.Write(EditPhase.Commit, committed) >> Submitted.Map(submit => submit(committed)).IfNone(unitIO);

        IO<Unit> Commit(string raw) => editor.Validate(raw).Match(Succ: Apply, Fail: error => Value.Edited(new Edit<string>(EditPhase.Preview, _ => error)));

        Seq<string> matchingSuggestions = !secret && Value.Settable
            ? rules.Suggestions.Filter(suggestion => Value.Value.ForAll(text => !string.Equals(suggestion, text, StringComparison.Ordinal)
                    && format.Culture.CompareInfo.IndexOf(suggestion, text, CompareOptions.IgnoreCase | CompareOptions.IgnoreNonSpace) >= 0))
                .Distinct().Strict()
            : [];
        Option<Part> part = Value.Settable
            ? Some<Part>(editor)
            : secret ? None : Some<Part>(new Part.Select(Selection.IfNone(() => new Bound<TextSelection>(
                new Key.Named(nameof(Selection)).Under(Value.Key), Value.Name, None, static _ => unitIO))));
        Key suggestKey = new Key.Named(nameof(TextRules.Suggestions)).Under(Value.Key);
        View textNode = new Text(Value.Value.Map(static text => new Span(text)).ToSeq()) {
            Key = Value.Key,
            Role = form == ControlForm.Code ? TypeRole.Code : TypeRole.Body,
            MaxLines = rules.Lines,
            Placeholder = Value.Mixed ? rules.Placeholder | Some("—") : rules.Placeholder,
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            Behavior = Behavior.None with { Part = part },
            Spoken = Reading.Described(Value, Accessible.Derived with {
                Role = AccessRole.TextBox,
                Help = Value.Help || rules.Placeholder,
                Value = secret ? None : Value.Value.Map(static held => (AccessValue)new AccessValue.Text(held)),
                Text = Value.Settable ? None : new AccessText {
                    ReadOnly = true,
                    MultiLine = multiLine,
                    Secret = secret,
                    Placeholder = rules.Placeholder,
                    MaxLength = rules.Length,
                },
            }),
        };
        View Suggested(string suggestion, int index) => new Flex(PhysicalAxis.Horizontal, new Text(suggestion) { Role = TypeRole.Body, MaxLines = 1 }) {
            Key = new Key.Ordinal((uint)index).Under(suggestKey),
            Style = new(StyleRole.ListRow),
            Behavior = Behavior.None with { Part = new Part.Press(_ => Commit(suggestion)) },
            Spoken = Accessible.Derived with { Role = AccessRole.MenuItem, Label = suggestion },
        };

        Option<View> suggestionPicker = !matchingSuggestions.IsEmpty
            ? Some<View>(new Opening(
                new Layers {
                    Key = suggestKey,
                    Style = new(StyleRole.Chevron) { States = [StyleState.Chosen] },
                    Spoken = Accessible.Derived with { Role = AccessRole.PopUpButton, Label = Value.Name },
                },
                new Lazy<View>(() => new Flex(PhysicalAxis.Vertical,
                    new Scroll(PhysicalAxis.Vertical, new Flex(PhysicalAxis.Vertical, matchingSuggestions.Map(Suggested))).Grown()) {
                    Style = new(StyleRole.Menu),
                    Spoken = Accessible.Derived with { Role = AccessRole.Menu, Label = Value.Name },
                })))
            : None;
        return new Flex(PhysicalAxis.Horizontal,
            (Icon.Map(static icon => (View)new Glyph(icon)) || (search ? Some<View>(new Layers { Style = new(StyleRole.Magnifier) }) : None)).ToSeq()
            + Seq(textNode)
            + suggestionPicker.ToSeq()
            + ((Clears || search) && Value.Value.Exists(static held => held.Length > 0) && Value.Settable
                ? Seq(Reading.Dismissed(Value, format, Commit("")))
                : [])) {
            Align = UnitPoint.Center,
            Style = new(StyleRole.Field) {
                States = Value.Marks.Union(Value.Settable ? [] : [StyleState.Disabled]),
                Rules = secret ? s_masked : StyleSheet.Empty,
            },
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            Behavior = Behavior.None with {
                Help = (Value.Refused.Map(static error => error.Message) || Value.Help).Map<View>(static help => new Text(help)),
                Lift = secret ? None : Some(Lift.Text(_ => Value.Value)),
                Drop = Value.Settable ? Some(Drop.Of<Transfer.Text>((dropped, _, _) => editor.Validate(dropped.Value).Map(Apply))) : None,
            },
        };
    }

    internal static bool Masked<T>(Domain<T> domain, Option<ControlForm> form) where T : notnull
        => domain is Domain<T>.Text { Rules.Secret: true } || form.Exists(static held => held == ControlForm.Secret);

    internal static string DecimalDigits(string text)
        => Ascii.IsValid(text) ? text : string.Concat(text.EnumerateRunes().Select(static rune =>
            Rune.GetUnicodeCategory(rune) is UnicodeCategory.DecimalDigitNumber ? ((char)('0' + (int)Rune.GetNumericValue(rune))).ToString() : rune.ToString()));

    internal static TextField Projected<T>(Bound<T> bound, Func<T, string> displayed, Func<Option<T>, string, Fin<T>> parsed) where T : notnull {
        return new(bound.Focused(value => Some(displayed(value)), (value, text) => Edited(Some(value), text), restored: bound.Restored)) {
            Confirm = Some<Func<string, Option<string>, Fin<string>>>((text, _) => Edited(bound.Value || bound.Reference || bound.Default, text).Map(_ => text)),
        };

        Fin<T> Edited(Option<T> value, string text) {
            string input = text.Trim();
            return value.Filter(held => displayed(held) is var shown
                && (string.Equals(shown, text, StringComparison.Ordinal) || string.Equals(shown, input, StringComparison.Ordinal))).Match(
                Some: static held => held,
                None: () => parsed(value, input));
        }
    }
}

public sealed record Tokens<T>(Bound<Seq<T>> Value) : View.Component where T : notnull {
    public Option<Seq<T>> Offered { get; init; }
    public Func<T, Item<T>> Face { get; init; } = static value => Item.Named(unit, value);

    // --- [DRAWING]

    public override View Drawn(Context context) {
        CultureInfo culture = Value.Formatted(context.Format).Culture;
        Item<T> Labeled(T item) => Face(item).In(culture);
        Seq<T> items = Value.Value.IfNone([]);
        Func<T, Key> identify = Item<T>.Identifier.IfNone(static () => static item => Item.KeyOf(item));
        Seq<(Key Key, T Value)> Indexed(Seq<T> current) => current.Fold((Counts: HashMap<Key, uint>(), Tokens: Seq<(Key, T)>()), (state, item) => {
            Key identity = identify(item);
            uint count = state.Counts.Find(identity).IfNone(0u);
            return (state.Counts.AddOrUpdate(identity, count + 1u), state.Tokens.Add((new Key.Ordinal(count).Under(identity), item)));
        }).Tokens;
        Seq<(Key Key, T Value)> rows = Indexed(items);
        Seq<Key> keys = rows.Map(static row => row.Key).Strict();
        HashSet<Key> window = toHashSet(keys);
        Seq<T> offered = Offered.IfNone(static () => StateShape.Of<T>() switch {
            StateShape.Choice { Items: var held } => toSeq(held.Map(static item => item.Item).OfType<T>()),
            StateShape.Cases { Instances: var held } => toSeq(held.OfType<T>()),
            StateShape.Value or StateShape.Record or StateShape.Sequence or StateShape.Mapping or StateShape.Maybe => [],
        });
        Part.Choose choose = new(keys) {
            Order = Value.Settable ? Some(Value.Focused(current => Some(Indexed(current).Map(static row => row.Key)),
                (current, order) => Keyed.Reordered(Indexed(current), static row => row.Key, window, order).Map(static row => row.Value))) : None,
            Ordered = Value.Settable,
            Removable = Value.Settable,
        };
        return Reading.Marked(new Flex(PhysicalAxis.Horizontal,
            Seq(choose.Drawn(member => new Flex(PhysicalAxis.Horizontal, rows.Map(row => member(
                Chip(Labeled(row.Value), row.Key, culture, Value.Edited(new Edit<Seq<T>>(EditPhase.Commit, current =>
                    Indexed(current).Filter(token => token.Key != row.Key).Map(static token => token.Value)))), row.Key))) { Wraps = true, Gap = Gap.Row }))
            + (Value.Settable ? Seq(new TextField(Entry(items, offered, Labeled, culture)).WithState(StyleState.Borderless)) : [])) {
            Wraps = true,
            Gap = Gap.Row,
            Style = new(StyleRole.Field),
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            Spoken = Accessible.Derived with { Role = AccessRole.List },
        }, Value);
    }

    private Flex Chip(Item<T> face, Key key, CultureInfo culture, IO<Unit> remove)
        => new(PhysicalAxis.Horizontal,
            face.Icon.Map(static icon => (View)new Glyph(icon)).ToSeq()
            + Seq<View>(new Text(face.Name) { Role = TypeRole.Body, MaxLines = 1 })
            + (Value.Settable
                ? Seq(Form.Dismiss(remove) with {
                    Key = new Key.Named("Remove").Under(key),
                    Spoken = Accessible.Derived with { Role = AccessRole.Button, Label = Messages.Of(typeof(View).Assembly).Write(culture, "Item.Remove", ("item", face.Name)) },
                })
                : [])) {
            Align = UnitPoint.Center,
            Style = new(StyleRole.Chip),
            Spoken = Accessible.Derived with { Role = AccessRole.ListItem, Label = face.Name, Help = face.Note },
        };

    private Bound<string> Entry(Seq<T> items, Seq<T> offered, Func<T, Item<T>> labeled, CultureInfo culture)
        => new(new Key.Named(nameof(Offered)).Under(Value.Key), Value.Name, Some(""), edit => when(edit.Phase == EditPhase.Commit, Value.Edited(new Edit<Seq<T>>(EditPhase.Commit, current =>
                from typed in edit.Change("")
                let trimmed = typed.Trim()
                from nonEmpty in Fault.Unless(trimmed.Length > 0, SkiaReason.Missing, typed)
                from item in (offered.Find(held => culture.CompareInfo.Compare(labeled(held).Name, trimmed, CompareOptions.IgnoreCase | CompareOptions.IgnoreNonSpace) is 0)
                        || (trimmed is T text ? Some(text) : None))
                    .ToFin(Fault.Of(SkiaReason.Missing, trimmed))
                select current.Add(item)))).As()) {
            Settable = Value.Settable,
            Domain = new Domain<string>.Text(new TextRules {
                Suggestions = offered.Filter(held => !items.Exists(item => EqDefault<T>.Equals(item, held))).Map(held => labeled(held).Name)
                    + Value.Domain switch {
                        Domain<Seq<T>>.Text { Rules: var rules } => rules.Suggestions,
                        Domain<Seq<T>>.Any or Domain<Seq<T>>.Measured or Domain<Seq<T>>.Offered or Domain<Seq<T>>.File => [],
                    },
            }),
        };
}

public sealed record ShortcutField(Bound<Shortcut> Value) : View.Component {
    public override View Drawn(Context context) {
        CultureInfo culture = Value.Formatted(context.Format).Culture;
        Messages messages = Messages.Of(typeof(View).Assembly);
        Option<string> label = Value.Value.Map(chord => chord.Spell(context.Theme.Host.Modifiers, culture, messages));
        return Reading.Marked(new Flex(PhysicalAxis.Horizontal,
            label.Map<View>(static text => new Text(text) { Role = TypeRole.Code, Style = new(StyleRole.Keycap) }).IfNone(Bound.Blank)) {
            Align = UnitPoint.Center,
            Style = new(StyleRole.Field) { States = Value.Settable ? [] : [StyleState.Disabled] },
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
                Value = label.Map<AccessValue>(static text => new AccessValue.Text(text)),
            },
        }, Value);
    }
}

public sealed record FileField<T>(Bound<T> Value) : View.Component where T : notnull {
    public ControlForm Form { get; init; } = ControlForm.Entry;
    public Option<Func<SKRect, IO<Option<T>>>> Pick { get; init; }
    public Option<Func<T, string>> Named { get; init; }

    // --- [DRAWING]

    public override View Drawn(Context context) {
        Option<Paths<T>> paths = Paths<T>.Derived;
        Func<T, string> named = Named.IfNone(() => paths.Map(static held => held.Read).IfNone(static () => static value => Item.Named(unit, value).Name));
        CultureInfo culture = Value.Formatted(context.Format).Culture;
        FileRules rules = Value.Domain switch {
            Domain<T>.File { Rules: var held } => held,
            Domain<T>.Any or Domain<T>.Measured or Domain<T>.Offered or Domain<T>.Text =>
                new FileRules(typeof(T).IsAssignableTo(typeof(DirectoryInfo)) ? FileChoice.Folder : FileChoice.Open),
        };
        Seq<string> allowed = rules.Choice == FileChoice.Folder
            ? []
            : rules.Kinds.Bind(static kind => kind.Extensions).Map(static ext => $".{ext.TrimStart('.')}").Strict();
        Fin<T> Admitted(Paths<T> held, string candidate)
            => Fault.Unless(candidate.Length > 0, SkiaReason.Missing, candidate)
                .Bind(_ => Fault.Unless(allowed.IsEmpty || allowed.Exists(ext => candidate.EndsWith(ext, StringComparison.OrdinalIgnoreCase)), SkiaReason.Unfit, candidate))
                .Bind(_ => held.Written(candidate));

        IO<Unit> Write(T value) => Value.Write(EditPhase.Commit, value);
        IO<Unit> Choose(Fin<T> value) => value.Match(Succ: Write, Fail: error => Value.Edited(new Edit<T>(EditPhase.Preview, _ => error)));
        Option<Part> picker = Pick.Map<Part>(pick => new Part.Press(frame => pick(frame).Bind(picked => picked.Map(Write).IfNone(unitIO))))
            || paths.Map<Part>(held => new Part.Browse(rules, Value.Value.Map(held.Read), chosen => Choose(Admitted(held, chosen))));
        View shown = paths.Match(
            Some: Entry,
            None: () => Value.Value.Map(value => (View)new Text(named(value)) { Role = TypeRole.Body, MaxLines = 1, Truncation = Fraction.Half }).IfNone(Bound.Blank));
        return Reading.Marked(new Flex(PhysicalAxis.Horizontal,
            Seq(shown with { BoxSizing = shown.BoxSizing with { Width = Sizing.Fill } })
            + picker.Filter(_ => Value.Settable).Map(part => (View)new Flex(PhysicalAxis.Horizontal, new Layers { Style = new(StyleRole.Overflow) }) {
                Key = new Key.Named("Browse").Under(Value.Key),
                Style = new(StyleRole.Button),
                Behavior = Behavior.None with { Part = part },
                Spoken = Accessible.Derived with { Role = AccessRole.Button, Label = Messages.Of(typeof(View).Assembly).Write(culture, "Value.Browse", ("field", Value.Name)) },
            }).ToSeq()) {
            Align = UnitPoint.Center,
            Style = new(StyleRole.Field),
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            Behavior = Behavior.None with {
                Drop = paths.Filter(_ => Value.Settable).Map(held => new Drop((transfer, _, _) => (transfer switch {
                    Transfer.Files { Entries: [var entry, ..] } => Admitted(held, entry.FullName),
                    Transfer.Text { Value: var text } => Admitted(held, text.Trim()),
                    Transfer.Files files => Fault.Of(SkiaReason.Missing, files),
                    Transfer.Keys or Transfer.Color => Fault.Of(SkiaReason.Unfit, transfer),
                }).Map(Write))),
            },
            Spoken = Accessible.Derived with { Value = Value.Value.Map(value => (AccessValue)new AccessValue.Text(named(value))) },
        }, Value);

        TextField Entry(Paths<T> path) {
            string Shown(T value) => Form == ControlForm.Path ? path.Read(value) : Path.GetFileName(Path.TrimEndingDirectorySeparator(path.Read(value)));
            Fin<T> InFolder(Option<T> value, string typed) => typed switch {
                [] => Fault.Of(SkiaReason.Missing, typed),
                var name => Admitted(path, value.Filter(_ => Form != ControlForm.Path)
                    .Bind(current => Optional(Path.GetDirectoryName(Path.TrimEndingDirectorySeparator(path.Read(current)))))
                    .Map(folder => Path.Combine(folder, name)).IfNone(name)),
            };
            return TextField.Projected(Value, Shown, InFolder);
        }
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
            var marks => Span.Cut(runs, marks.Bind(static mark => Seq(mark.At.Start.Value, mark.At.End.Value)))
                .Offsets(0, static (at, piece) => at + piece.Text.Length, (piece, at) => marks
                    .Filter(mark => mark.At.Start.Value <= at && mark.At.End.Value >= at + piece.Text.Length)
                    .Fold(piece, static (held, mark) => held with { Role = mark.Role | held.Role, States = held.States.Union(mark.States) })),
        };

    public Seq<System.Range> Ranges(string text, CultureInfo culture)
        => Terms.IsEmpty ? [] : toSeq(LanguageExt.List.unfold(0, start =>
            from hits in Hits(text, culture, start)
            from last in hits.Last.Filter(hit => hit.End.Value > start)
            select (hits.Filter(static hit => hit.Start.Value < hit.End.Value), last.End.Value))).Flatten();

    private Option<Seq<System.Range>> Hits(string text, CultureInfo culture, int start = 0)
        => Terms.FoldM(Seq<System.Range>(), (hits, term) => Located(hits.Last.Map(static hit => hit.End.Value).IfNone(start), text, culture, term).Map(hit => hits.Add(hit))).As();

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

    private static Fin<TPath> Found<TPath>(Func<TPath> made, string path) where TPath : FileSystemInfo => Try.lift(made).Run().MapFail(error => Fault.Of(SkiaReason.Unreadable, path, inner: error));
}
