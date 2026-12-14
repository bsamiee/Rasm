using System.Diagnostics.Tracing;
using System.Globalization;
using NodaTime;
using NodaTime.Text;
using Rasm.UI.Automation;
using Rasm.UI.Controls.Primitives;
using Rasm.UI.Input;
using Rasm.UI.Layout;
using Rasm.UI.Styling;
using Rasm.UI.Typography;
using SuperLinq;

namespace Rasm.UI.Controls;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Row<TItem>(TItem Item, Key Key, int Depth, Option<bool> Open) where TItem : notnull {
    public Seq<View> Lead(Option<IO<Unit>> toggle) => LanguageExt.Seq.repeat(Disclosure.Chevron(None, None), Depth).Add(Disclosure.Chevron(Open, toggle));
}

public static class Row {
    public static Seq<Row<TItem>> Flatten<TItem>(Seq<TItem> roots, Func<TItem, Seq<TItem>> children, Func<TItem, Key> key, Func<TItem, bool> open, Func<TItem, bool> keep) where TItem : notnull {
        return roots.Bind(root => toSeq(SuperEnumerable.TraverseDepthFirst(Laid(root, 0), node => node.Opened ? children(node.Item).Map(item => Laid(item, node.Depth + 1)) : []))).Strict().Rev()
            .Fold(Seq<Row<TItem>>(), (below, node) => {
                bool holding = node.Opened ? below.Head.Exists(next => next.Depth > node.Depth) : SuperEnumerable.TraverseDepthFirst(node.Item, item => children(item)).Skip(1).Any(keep);
                return holding || keep(node.Item) ? new Row<TItem>(node.Item, key(node.Item), node.Depth, holding ? Some(node.Opened) : None).Cons(below) : below;
            });

        (TItem Item, int Depth, bool Opened) Laid(TItem item, int depth) => (item, depth, open(item));
    }

    public static Func<HashSet<Key>, View> Windowed<TItem>(Seq<Row<TItem>> rows, Part.Choice choice, Func<Row<TItem>, View> face, StyleRole role) where TItem : notnull
        => choice.Windowed(rows, static row => row.Key, row => face(row) with { Sticks = row.Open.Map(static _ => PhysicalAxis.Vertical) }, new Tracks([Sizing.Grow.Unit]), role);

    public static Func<HashSet<Key>, View> Wrapped<TItem>(Seq<Row<TItem>> rows, Part.Choice choice, Func<Row<TItem>, View> face, StyleRole role) where TItem : notnull {
        View list = choice.Drawn(member => new View.Flex(PhysicalAxis.Vertical, rows.Map(row => member(face(row) with { Role = role, Sticks = row.Open.Map(static _ => PhysicalAxis.Vertical) }, row.Key))) { Width = Sizing.Grow.Unit });
        return _ => list;
    }
}

public sealed record Search(Seq<string> Terms) {
    private const CompareOptions Folded = CompareOptions.IgnoreCase | CompareOptions.IgnoreNonSpace;

    public static Search Everything { get; } = new(Seq<string>());

    public Search(string pattern) : this(toSeq(pattern.Split('*', StringSplitOptions.RemoveEmptyEntries))) { }

    internal static Search Of(Option<TextField> field) => field.Map(static held => held.Search).IfNone(Everything);

    public bool Matches(string text, CultureInfo culture) => Hits(text, culture).IsSome;

    public Seq<Span> Marked(string text, CultureInfo culture) => Marked(text, [text], [], culture);

    internal Seq<Span> Marked(string text, Seq<Span> runs, Seq<(System.Range At, Option<StyleRole> Role, HashSet<StyleState> States)> under, CultureInfo culture) {
        Seq<(System.Range At, Option<StyleRole> Role, HashSet<StyleState> States)> marks = (under + Hits(text, culture).IfNone([]).Map(static hit => (At: hit, Role: Some(StyleRole.Mark), States: HashSet<StyleState>()))).Strict();
        Seq<Span> pieces = marks.IsEmpty ? runs.Filter(static run => run.Text.Length > 0) : Span.Cut(runs, marks.Bind(static mark => Seq(mark.At.Start.Value, mark.At.End.Value)));
        return marks.IsEmpty ? pieces : toSeq(pieces.AsEnumerable().Zip(SuperEnumerable.Scan(pieces, 0, static (at, piece) => at + piece.Text.Length), (piece, at) =>
            marks.Filter(mark => mark.At.Start.Value <= at && mark.At.End.Value >= at + piece.Text.Length)
                .Fold(piece, static (held, mark) => held with { Role = mark.Role | held.Role, States = held.States.Union(mark.States) })).ToArray());
    }

    private Option<Seq<System.Range>> Hits(string text, CultureInfo culture)
        => Terms.FoldM(Seq<System.Range>(), (hits, term) => {
            int at = hits.Last.Map(static hit => hit.End.Value).IfNone(0);
            int index = culture.CompareInfo.IndexOf(text.AsSpan(at), term.AsSpan(), Folded, out int length);
            return index < 0 ? Option<Seq<System.Range>>.None : Some(hits.Add((at + index)..(at + index + length)));
        }).As();
}

public sealed record TextField(Option<string> Text, Func<Edit<string>, IO<Unit>> Edited) {
    private static readonly Key s_entry = new Key.Named("entry");

    public Option<string> Placeholder { get; init; }
    public Option<StyleRole> Glyph { get; init; }
    public bool Clears { get; init; }
    public Option<int> MaxLines { get; init; } = Some(1);

    public Search Search => Text.Map(static text => new Search(text)).IfNone(Search.Everything);

    public View Drawn
        => new View.Flex(PhysicalAxis.Horizontal,
            Glyph.Map(static role => (View)new View.Box { Role = role, Align = UnitPoint.Center }).ToSeq()
            + Seq<View>(new View.Text(Text.ToSeq().Map(static text => (Span)text)) {
                Key = s_entry,
                MaxLines = MaxLines,
                Placeholder = Placeholder,
                Width = Sizing.Grow.Unit,
                Edited = Some(Edited),
                Accessible = new Accessible { Role = AccessRole.TextBox, Label = Placeholder },
            })
            + (Clears && Text.Exists(static text => text.Length > 0) ? Seq(Part.Press.Dismiss(Edited(Edit.Of(EditPhase.Commit, "")))) : [])) {
            Role = StyleRole.Field,
            Width = Sizing.Grow.Unit,
        };
}

public sealed record ValueTree<TItem>(Seq<TItem> Roots, Func<TItem, Key> Keyed, Func<TItem, Seq<TItem>> Children, Func<TItem, string> Name, Func<TItem, string> Value, Func<Seq<Key>, Part.Choice> Choice)
    where TItem : notnull {
    public Func<TItem, Option<string>> Kind { get; init; } = static _ => None;
    public HashSet<Key> Open { get; init; }
    public Func<Edit<HashSet<Key>>, IO<Unit>> Toggled { get; init; } = static _ => IO.pure(unit);
    public Search Find { get; init; } = Search.Everything;
    public Option<Func<Seq<TItem>, string>> Path { get; init; }

    public HashSet<Key> Opened(int depth)
        => toHashSet(Row.Flatten(Roots.Map(static root => (Item: root, Depth: 0)), node => node.Depth < depth ? Children(node.Item).Map(item => (Item: item, Depth: node.Depth + 1)) : [], node => Keyed(node.Item), static _ => true, static _ => true)
            .Filter(static row => row.Open.IsSome).Map(static row => row.Key));

    public Func<HashSet<Key>, View> Drawn(CultureInfo culture) {
        Seq<Row<TItem>> rows = Row.Flatten(Roots, Children, Keyed, item => !Find.Terms.IsEmpty || Open.Contains(Keyed(item)), item => Find.Terms.IsEmpty || Find.Matches(Name(item), culture) || Find.Matches(Value(item), culture));
        Lazy<HashMap<Key, Seq<TItem>>> chains = new(() => toHashMap(rows.AsEnumerable().Zip(SuperEnumerable.Scan(rows, Seq<TItem>(), static (chain, row) => chain.Take(row.Depth).Add(row.Item)).Skip(1), static (row, chain) => (row.Key, chain))));
        Func<HashSet<Key>, View> listed = Row.Windowed(rows, Choice(rows.Map(static row => row.Key).Strict()), row => Face(row, culture), StyleRole.ListRow);
        return realized => new View.Scroll(PhysicalAxis.Vertical, listed(realized) with {
            Lift = Lift.Text(key => chains.Value.Find(key).Bind(chain => Path.Map(path => path(chain)) || chain.Last.Map(Value))),
            Accessible = new Accessible { Role = AccessRole.Tree },
        }).Grown;
    }

    private View.Flex Face(Row<TItem> row, CultureInfo culture) {
        Seq<TItem> below = Children(row.Item);
        string name = Name(row.Item);
        return new View.Flex(PhysicalAxis.Horizontal,
            row.Lead(Some(Toggled(Edit.Of(EditPhase.Commit, Open.SymmetricExcept([row.Key])))))
            + Seq<View>(
                new View.Text(Find.Marked(name, culture)) { MaxLines = 1 },
                new View.Text(Find.Marked(Value(row.Item), culture)) { Role = StyleRole.Code, MaxLines = 1, Width = Sizing.Grow.Unit })
            + Kind(row.Item).Map(static kind => (View)new View.Text([kind]) { Role = StyleRole.Caption }).ToSeq()
            + (below.IsEmpty ? [] : Seq<View>(new View.Text([below.Count.ToString(culture)]) { Role = StyleRole.Badge }))) {
            Accessible = new Accessible { Role = AccessRole.TreeItem, Label = name, Expanded = row.Open },
        };
    }
}

public sealed record Levels(HashSet<EventLevel> Shown, Func<EventLevel, string> Named, Func<Edit<HashSet<EventLevel>>, IO<Unit>> Edited);

public sealed record Log<TEntry>(Seq<TEntry> Entries, Func<TEntry, Key> Keyed, Func<TEntry, Instant> Time, Func<TEntry, EventLevel> Level, Func<TEntry, string> Message, Func<Seq<Key>, Part.Choice> Choice)
    where TEntry : notnull {
    public Func<TEntry, Option<string>> Source { get; init; } = static _ => None;
    public Func<TEntry, Map<string, string>> Fields { get; init; } = static _ => default;
    public Option<Levels> Levels { get; init; }
    public Option<TextField> Filter { get; init; }
    public Option<LocalTimePattern> Stamp { get; init; }
    public DateTimeZone Zone { get; init; } = DateTimeZone.Utc;
    public bool Grouped { get; init; } = true;
    public bool Wrap { get; init; }
    public bool Follows { get; init; } = true;

    public Func<HashSet<Key>, View> Drawn(CultureInfo culture) {
        Search query = Search.Of(Filter);
        Func<TEntry, Option<string>> stamped = Stamp.Map(pattern => pattern.WithCulture(culture)).Match<Func<TEntry, Option<string>>>(
            Some: pattern => entry => Some(pattern.Format(Time(entry).InZone(Zone).TimeOfDay)),
            None: static () => static _ => None);
        Seq<TEntry> kept = Entries.Filter(entry => Levels.ForAll(levels => levels.Shown.Contains(Level(entry)))
            && (query.Matches(Message(entry), culture) || Source(entry).Exists(source => query.Matches(source, culture))));
        Seq<(TEntry Entry, int Count)> runs = Grouped
            ? toSeq(kept.AsIterable().GroupAdjacent(entry => (Level(entry), Source(entry), Message(entry))).Select(static run => (Entry: run.First(), Count: run.Count())))
            : kept.Map(static entry => (Entry: entry, Count: 1));
        Seq<Row<(TEntry Entry, int Count)>> rows = runs.Map(run => new Row<(TEntry Entry, int Count)>(run, Keyed(run.Entry), 0, None)).Strict();
        Lazy<HashMap<Key, TEntry>> keyed = new(() => toHashMap(rows.Map(static row => (row.Key, row.Item.Entry))));
        Part.Choice choice = Choice(rows.Map(static row => row.Key).Strict());
        Func<Row<(TEntry Entry, int Count)>, View> face = row => Line(row.Item.Entry, row.Item.Count, stamped(row.Item.Entry), query, culture);
        Func<HashSet<Key>, View> listed = Wrap ? Row.Wrapped(rows, choice, face, StyleRole.ListRow) : Row.Windowed(rows, choice, face, StyleRole.ListRow);
        Lift lift = Lift.Text(key => keyed.Value.Find(key).Map(entry => string.Join(' ', stamped(entry).ToSeq() + Source(entry).ToSeq() + Seq(Message(entry)))));
        Seq<View> bar = Levels.Map(levels => toSeq(Entries.CountBy(Level).OrderBy(static group => group.Key)).Map(group => new Toggle(levels.Shown.Contains(group.Key),
            edit => levels.Edited(edit.Map(shown => shown ? levels.Shown.TryAdd(group.Key) : levels.Shown.Remove(group.Key)).As())) {
            Kind = ToggleKind.Button,
            Content = [
                new View.Box { Role = StyleRole.Status, States = Signal(group.Key) },
                new View.Text([levels.Named(group.Key)]),
                new View.Text([group.Value.ToString(culture)]) { Role = StyleRole.Caption },
            ],
        }.Drawn).Strict()).IfNone([]) + Filter.Map(static field => field.Drawn).ToSeq();
        Seq<View> above = bar.IsEmpty ? [] : [new View.Flex(PhysicalAxis.Horizontal, bar) { Role = StyleRole.Toolbar, Width = Sizing.Grow.Unit, Accessible = new Accessible { Role = AccessRole.Toolbar } }];
        return realized => new View.Flex(PhysicalAxis.Vertical, above.Add(new View.Scroll(PhysicalAxis.Vertical, listed(realized) with { Lift = lift }) { KeepsEnd = Follows }.Grown)).Grown;
    }

    private View.Flex Line(TEntry entry, int count, Option<string> stamp, Search query, CultureInfo culture) {
        HashSet<StyleState> signal = Signal(Level(entry));
        return new View.Flex(PhysicalAxis.Horizontal,
            stamp.Map(static text => (View)new View.Text([text]) { Role = StyleRole.Code }).ToSeq()
            + Seq<View>(new View.Box { Role = StyleRole.Status, States = signal, Opacity = signal.IsEmpty ? Fraction.MinValue : Fraction.MaxValue })
            + Source(entry).Map(source => (View)new View.Text(query.Marked(source, culture)) { Role = StyleRole.Caption, MaxLines = 1 }).ToSeq()
            + Seq<View>(new View.Text(query.Marked(Message(entry), culture)) { MaxLines = Wrap ? None : Some(1), Width = Sizing.Grow.Unit })
            + Fields(entry).ToSeq().Map(static field => (View)new View.Flex(PhysicalAxis.Horizontal, [new View.Text([field.Key]) { Role = StyleRole.Caption }, new View.Text([field.Value]) { Role = StyleRole.Code }]) { Role = StyleRole.Chip })
            + (count > 1 ? Seq<View>(new View.Text([count.ToString(culture)]) { Role = StyleRole.Badge }) : [])) {
            Width = Sizing.Grow.Unit,
            States = signal,
        };
    }

    private static HashSet<StyleState> Signal(EventLevel level)
        => level switch {
            EventLevel.Critical or EventLevel.Error => [StyleState.Faulted],
            EventLevel.Warning => [StyleState.Warning],
            _ => [],
        };
}
