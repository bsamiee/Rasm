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
        return roots.Bind(root => Laid(root, 0)).Strict();

        Seq<Row<TItem>> Laid(TItem item, int depth) {
            bool opened = open(item);
            Seq<Row<TItem>> below = opened ? children(item).Bind(child => Laid(child, depth + 1)).Strict() : [];
            bool holding = opened ? !below.IsEmpty : children(item).Exists(Holds);
            return holding || keep(item) ? new Row<TItem>(item, key(item), depth, holding ? Some(opened) : None).Cons(below) : [];
        }

        bool Holds(TItem item) => keep(item) || children(item).Exists(Holds);
    }

    public static View Drawn<TItem>(Seq<Row<TItem>> rows, Func<Seq<Key>, Part.Choice> choice, Func<Row<TItem>, View> drawn, HashSet<Key> realized, bool wraps = false) where TItem : notnull {
        Part.Choice chosen = choice(rows.Map(static row => row.Key).Strict());
        View.Lazy lazy = chosen.Drawn(rows.Map(static row => (row.Key, row)), Face, PhysicalAxis.Vertical, new Tracks([Sizing.Grow.Unit]), wraps ? toHashSet(chosen.Items) : realized);
        return wraps
            ? new View.Flex(PhysicalAxis.Vertical, lazy.Items.Choose(lazy.Realized.Find).Map(face => face with { Role = face.Role | Some(lazy.Rows) })) { Width = Sizing.Grow.Unit, Part = lazy.Part, Accessible = lazy.Accessible }
            : (from first in lazy.Items.Head
               from face in lazy.Realized.Find(first) || rows.Find(row => row.Key == first).Map(Face)
               from role in face.Role
               select lazy with { Rows = role }).IfNone(lazy);

        View Face(Row<TItem> row) => drawn(row) with { Sticks = row.Open.Map(static _ => PhysicalAxis.Vertical) };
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
    public HashSet<Key> Realized { get; init; }

    public HashSet<Key> Opened(int depth)
        => toHashSet(Row.Flatten(Roots.Map(static root => (Item: root, Depth: 0)), node => node.Depth < depth ? Children(node.Item).Map(item => (Item: item, Depth: node.Depth + 1)) : [], node => Keyed(node.Item), static _ => true, static _ => true)
            .Filter(static row => row.Open.IsSome).Map(static row => row.Key));

    public View Drawn(CultureInfo culture) {
        Seq<Row<TItem>> rows = Row.Flatten(Roots, Children, Keyed, item => !Find.Terms.IsEmpty || Open.Contains(Keyed(item)), item => Find.Matches(Name(item), culture) || Find.Matches(Value(item), culture));
        Lazy<HashMap<Key, Seq<TItem>>> chains = new(() => toHashMap(rows.AsEnumerable().Zip(SuperEnumerable.Scan(rows, Seq<TItem>(), static (chain, row) => chain.Take(row.Depth).Add(row.Item)).Skip(1), static (row, chain) => (row.Key, chain))));
        return new View.Scroll(PhysicalAxis.Vertical, Row.Drawn(rows, Choice, row => Face(row, culture), Realized) with {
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
    public HashSet<Key> Realized { get; init; }

    public View Drawn(CultureInfo culture) {
        Search query = Search.Of(Filter);
        Func<TEntry, Option<string>> stamped = Stamp.Map(pattern => pattern.WithCulture(culture)).Match<Func<TEntry, Option<string>>>(
            Some: pattern => entry => Some(pattern.Format(Time(entry).InZone(Zone).TimeOfDay)),
            None: static () => static _ => None);
        Seq<TEntry> kept = Entries.Filter(entry => Levels.ForAll(levels => levels.Shown.Contains(Level(entry)))
            && (query.Matches(Message(entry), culture) || Source(entry).Exists(source => query.Matches(source, culture))));
        Seq<(TEntry Entry, int Count)> runs = Grouped
            ? toSeq(kept.AsIterable().GroupAdjacent(entry => (Level(entry), Source(entry), Message(entry))).Select(static run => (Entry: run.First(), Count: run.Count())))
            : kept.Map(static entry => (Entry: entry, Count: 1));
        Seq<Row<(TEntry Entry, int Count)>> rows = runs.Map(run => new Row<(TEntry Entry, int Count)>(run, Keyed(run.Entry), 0, None));
        Lazy<HashMap<Key, TEntry>> keyed = new(() => toHashMap(rows.Map(static row => (row.Key, row.Item.Entry))));
        View listed = Row.Drawn(rows, Choice, row => Line(row.Item.Entry, row.Item.Count, stamped(row.Item.Entry), query, culture), Realized, Wrap) with {
            Lift = Lift.Text(key => keyed.Value.Find(key).Map(entry => string.Join(' ', stamped(entry).ToSeq() + Source(entry).ToSeq() + Seq(Message(entry))))),
        };
        Seq<View> bar = Levels.Map(levels => toSeq(Entries.CountBy(Level).OrderBy(static group => group.Key)).Map(group => new Toggle(levels.Shown.Contains(group.Key),
            edit => levels.Edited(edit.Map(shown => shown ? levels.Shown.TryAdd(group.Key) : levels.Shown.Remove(group.Key)).As())) {
            Kind = ToggleKind.Button,
            Content = [
                new View.Box { Role = StyleRole.Status, States = Signal(group.Key) },
                new View.Text([levels.Named(group.Key)]),
                new View.Text([group.Value.ToString(culture)]) { Role = StyleRole.Caption },
            ],
        }.Drawn)).IfNone([]) + Filter.Map(static field => field.Drawn).ToSeq();
        return new View.Flex(PhysicalAxis.Vertical,
            (bar.IsEmpty ? [] : Seq<View>(new View.Flex(PhysicalAxis.Horizontal, bar) { Role = StyleRole.Toolbar, Width = Sizing.Grow.Unit, Accessible = new Accessible { Role = AccessRole.Toolbar } }))
            .Add(new View.Scroll(PhysicalAxis.Vertical, listed) { KeepsEnd = Follows }.Grown)).Grown;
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
            Role = StyleRole.ListRow,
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
