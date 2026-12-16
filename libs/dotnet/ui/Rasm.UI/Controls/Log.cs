using System.Diagnostics.Tracing;
using System.Globalization;
using NodaTime;
using NodaTime.Text;
using Rasm.UI.Accessibility;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Values;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Parts;
using Rasm.UI.Styling;
using SuperLinq;

namespace Rasm.UI.Controls;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record LogEntry(Key Key, Instant At, EventLevel Level, string Message) {
    public Option<string> Source { get; init; }
    public Map<string, string> Fields { get; init; }
}

public sealed record Log(Seq<LogEntry> Entries) : View.Component {

    // --- [STATE]

    public Option<Bound<HashSet<EventLevel>>> Levels { get; init; }
    public Option<Bound<string>> Query { get; init; }
    public Option<Bound<Selection>> Chosen { get; init; }
    public Option<LocalTimePattern> Stamp { get; init; }
    public DateTimeZone Zone { get; init; } = DateTimeZone.Utc;
    public bool Grouped { get; init; } = true;
    public bool Wrap { get; init; }
    public bool Follows { get; init; } = true;

    // --- [DRAWING]

    public override View Drawn(Context context) {
        CultureInfo culture = context.Format.Culture;
        Search found = Query.Bind(static query => query.Value).Map(Search.Of).IfNone(Search.Everything);
        Option<LocalTimePattern> stamp = Stamp.Map(pattern => pattern.WithCulture(culture));
        Seq<(LogEntry Entry, int Count)> runs = Runs(found, culture);
        HashMap<Key, (LogEntry Entry, int Count)> keyed = toHashMap(runs.Map(static run => (run.Entry.Key, run)));
        Seq<Key> keys = runs.Map(static run => run.Entry.Key).Strict();
        Func<Key, View> lined = key => Line(culture, found, stamp, keyed[key]);
        Part.Choose choose = new(keys, Chosen.IfNone(Selection.Unbound));
        View listed = Wrap ? choose.Drawn(member => new Flex(PhysicalAxis.Vertical, keys.Map(key => member(lined(key), key)))) : choose.Listed(PhysicalAxis.Vertical, lined);
        return new Flex(PhysicalAxis.Vertical,
            Bar(culture).ToSeq().Add(new Scroll(PhysicalAxis.Vertical, listed with {
                Behavior = listed.Behavior with {
                    Lift = Lift.Text(key => keyed.Find(key).Map(run => string.Join(' ', Stamped(stamp, run.Entry).ToSeq() + run.Entry.Source.ToSeq() + Seq(run.Entry.Message)))),
                },
            }) {
                Rules = new ScrollRules { KeepsEnd = Follows },
            }.Grown())).Grown();
    }

    private Seq<(LogEntry Entry, int Count)> Runs(Search found, CultureInfo culture) {
        Option<HashSet<EventLevel>> levels = Levels.Bind(static levels => levels.Value);
        Seq<LogEntry> entries = Entries.Filter(entry => levels.ForAll(shown => shown.Contains(entry.Level))
            && (found.Terms.IsEmpty || found.Matches(entry.Message, culture) || entry.Source.Exists(source => found.Matches(source, culture))
                || entry.Fields.ToSeq().Exists(field => found.Matches(field.Key, culture) || found.Matches(field.Value, culture))));
        return Grouped
            ? toSeq(entries.AsEnumerable().GroupAdjacent(static entry => (entry.Level, entry.Source, entry.Message, entry.Fields))
                .Select(static run => (Entry: run.First(), Count: run.Count())))
            : entries.Map(static entry => (Entry: entry, Count: 1));
    }

    private Option<string> Stamped(Option<LocalTimePattern> stamp, LogEntry entry) => stamp.Map(pattern => pattern.Format(entry.At.InZone(Zone).TimeOfDay));

    private Flex Line(CultureInfo culture, Search found, Option<LocalTimePattern> stamp, (LogEntry Entry, int Count) run)
        => new(PhysicalAxis.Horizontal,
            Stamped(stamp, run.Entry).Map(static text => (View)new Text(text) { Role = TypeRole.Code }).ToSeq()
            + Seq<View>(new Layers { Style = new(StyleRole.Status) { States = Signal(run.Entry.Level), Opacity = Signal(run.Entry.Level).IsEmpty ? Fraction.MinValue : Fraction.MaxValue } })
            + run.Entry.Source.Map(source => (View)new Text(found.Marked(source, culture)) { Role = TypeRole.Note, Layout = new TextLayout { MaxLines = 1 } }).ToSeq()
            + Seq(new Text(found.Marked(run.Entry.Message, culture)) { Layout = new TextLayout { MaxLines = Wrap ? None : Some(1) } }.Stretched(PhysicalAxis.Horizontal))
            + run.Entry.Fields.ToSeq().Map(field => (View)new Flex(PhysicalAxis.Horizontal, new Text(found.Marked(field.Key, culture)) { Role = TypeRole.Note }, new Text(found.Marked(field.Value, culture)) { Role = TypeRole.Code }) { Style = new(StyleRole.Chip) })
            + (run.Count > 1 ? Seq<View>(new Text(run.Count.ToString(culture)) { Style = new(StyleRole.Badge), Layout = new TextLayout { VerticalAlignment = Fraction.Half } }) : [])) {
            Style = Look.None with { States = Signal(run.Entry.Level) },
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
        };

    private Option<View> Bar(CultureInfo culture)
        => (Levels.Map(levels => toSeq(Entries.CountBy(static entry => entry.Level).OrderBy(static group => group.Key))
                    .Map(static group => (Level: group.Key, Name: group.Key.ToString(), Count: group.Value))
                    .Map(group => (View)new Toggle(new Bound<bool>(new Key.Named(group.Name), group.Name, levels.Value.Map(shown => shown.Contains(group.Level)), edit => levels.Edited(edit.In<HashSet<EventLevel>>(
                        shown => Some(shown.Contains(group.Level)),
                        (shown, on) => on ? shown.TryAdd(group.Level) : shown.Remove(group.Level)))) {
                        Settable = levels.Settable,
                    }) {
                        Form = ControlForm.Button,
                        Content = [
                            new Layers { Style = new(StyleRole.Status) { States = Signal(group.Level) } },
                            new Text(Messages.Of(typeof(View).Assembly).Write(culture, group.Name)),
                            new Text(group.Count.ToString(culture)) { Role = TypeRole.Note },
                        ],
                    }))
                .IfNone([])
            + Query.Map(static query => (View)new TextField(query) { Form = ControlForm.Search }).ToSeq()) switch {
            { IsEmpty: true } => None,
                var bar => Some<View>(new Flex(PhysicalAxis.Horizontal, bar) {
                    Style = new(StyleRole.Toolbar),
                    BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
                    Spoken = Accessible.Derived with { Role = AccessRole.Toolbar },
                }),
            };

    private static HashSet<StyleState> Signal(EventLevel level)
        => level switch {
            EventLevel.Critical or EventLevel.Error => [StyleState.Refused],
            EventLevel.Warning => [StyleState.Warning],
            _ => [],
        };
}
