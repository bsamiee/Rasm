using System.Diagnostics.Tracing;
using System.Globalization;
using NodaTime;
using NodaTime.Text;
using Rasm.Presentation.Accessibility;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Editing.Properties;
using Rasm.Presentation.Editing.Values;
using Rasm.Presentation.Interfaces;
using Rasm.Presentation.Layout;
using Rasm.Presentation.Parts;
using Rasm.Presentation.Styling;
using SuperLinq;

namespace Rasm.Presentation.Controls;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record LogEntry(Key Key, Instant At, EventLevel Level, string Message) {
    public Option<string> Source { get; init; }
    public Map<string, string> Fields { get; init; }
}

internal sealed record LogProjection(
    Seq<(LogEntry Entry, int Count)> Runs,
    HashMap<Key, (LogEntry Entry, int Count)> ByKey,
    Seq<Key> Keys) {
    internal static LogProjection Build(Seq<LogEntry> entries, Option<HashSet<EventLevel>> levels, Search found, bool grouped, CultureInfo culture) {
        Seq<LogEntry> filtered = entries.Filter(entry => levels.ForAll(shown => shown.Contains(entry.Level))
            && (found.Terms.IsEmpty || found.Matches(entry.Message, culture) || entry.Source.Exists(source => found.Matches(source, culture))
                || entry.Fields.ToSeq().Exists(field => found.Matches(field.Key, culture) || found.Matches(field.Value, culture)))).Strict();
        Seq<(LogEntry Entry, int Count)> runs = (grouped
            ? toSeq(filtered.AsEnumerable().GroupAdjacent(static entry => (entry.Level, entry.Source, entry.Message, entry.Fields))
                .Select(static run => (Entry: run.First(), Count: run.Count())))
            : filtered.Map(static entry => (Entry: entry, Count: 1))).Strict();
        return new(runs, toHashMap(runs.Map(static run => (run.Entry.Key, run))), runs.Map(static run => run.Entry.Key).Strict());
    }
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
        LogProjection projection = LogProjection.Build(Entries, Levels.Bind(static levels => levels.Value), found, Grouped, culture);
        float lineHeight = float.Max(16f, context.Theme.Control);
        int charsPerLine = int.Max(20, (int)(float.Max(160f, context.Width) / float.Max(6f, lineHeight * 0.35f)));
        Option<Key> anchor = Chosen.Bind(static chosen => chosen.Value).Bind(static value => value.Lead);
        Part.Choose choose = new(projection.Keys, Chosen);
        List listed = choose.Listed(PhysicalAxis.Vertical, key =>
            projection.ByKey.Find(key).Map(run => (View)Line(culture, found, stamp, run)).IfNone(static () => new Layers())) with {
            VariableExtent = Wrap,
            Estimate = Wrap
                ? Some<Func<Key, float>>(key => projection.ByKey.Find(key)
                    .Map(run => float.Max(1, (run.Entry.Message.Length + charsPerLine - 1) / charsPerLine) * lineHeight)
                    .IfNone(lineHeight))
                : None,
            Anchor = anchor,
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            Behavior = Behavior.None with {
                Part = choose,
                Lift = Lift.Text(key => projection.ByKey.Find(key).Map(run => string.Join(' ', Stamped(stamp, run.Entry).ToSeq() + run.Entry.Source.ToSeq() + Seq(run.Entry.Message)))),
            },
        };
        return new Flex(PhysicalAxis.Vertical,
            Bar(culture).ToSeq().Add(new Scroll(PhysicalAxis.Vertical, listed) {
                KeepsEnd = Follows,
            }.Grown())).Grown();
    }

    private Option<string> Stamped(Option<LocalTimePattern> stamp, LogEntry entry) => stamp.Map(pattern => pattern.Format(entry.At.InZone(Zone).TimeOfDay));

    private Flex Line(CultureInfo culture, Search found, Option<LocalTimePattern> stamp, (LogEntry Entry, int Count) run)
        => new(PhysicalAxis.Horizontal,
            Stamped(stamp, run.Entry).Map(static text => (View)new Text(text) { Role = TypeRole.Code }).ToSeq()
            + Seq<View>(new Layers { Style = new(StyleRole.Status) { States = Signal(run.Entry.Level), Opacity = Signal(run.Entry.Level).IsEmpty ? Fraction.MinValue : Fraction.MaxValue } })
            + run.Entry.Source.Map(source => (View)new Text(found.Marked(source, culture)) { Role = TypeRole.Note, MaxLines = 1 }).ToSeq()
            + Seq(new Text(found.Marked(run.Entry.Message, culture)) { MaxLines = Wrap ? None : Some(1) }.Stretched(PhysicalAxis.Horizontal))
            + run.Entry.Fields.ToSeq().Map(field => (View)new Flex(PhysicalAxis.Horizontal, new Text(found.Marked(field.Key, culture)) { Role = TypeRole.Note }, new Text(found.Marked(field.Value, culture)) { Role = TypeRole.Code }) { Style = new(StyleRole.Chip) })
            + (run.Count > 1 ? Seq<View>(new Text(run.Count.ToString(culture)) { Style = new(StyleRole.Badge), VerticalAlignment = Fraction.Half }) : [])) {
            Style = Look.None with { States = Signal(run.Entry.Level) },
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
        };

    private Option<View> Bar(CultureInfo culture)
        => (Levels.Map(levels => toSeq(Entries.CountBy(static entry => entry.Level).OrderBy(static group => group.Key))
                    .Map(static group => (Level: group.Key, Name: group.Key.ToString(), Count: group.Value))
                    .Map(group => (View)new Toggle(new Bound<bool>(new Key.Named(group.Name), Messages.Of(typeof(View).Assembly).Write(culture, group.Name), levels.Value.Map(shown => shown.Contains(group.Level)), edit => levels.Edited(edit.In<HashSet<EventLevel>>(
                        shown => Some(shown.Contains(group.Level)),
                        (shown, on) => on ? shown.TryAdd(group.Level) : shown.Remove(group.Level)))) {
                        Settable = levels.Settable,
                    }) {
                        Key = new Key.Named($"Level:{group.Name}"),
                        Form = ControlForm.Button,
                        Content = [
                            new Layers { Style = new(StyleRole.Status) { States = Signal(group.Level) } },
                            new Text(Messages.Of(typeof(View).Assembly).Write(culture, group.Name)),
                            new Text(group.Count.ToString(culture)) { Role = TypeRole.Note },
                        ],
                    }))
                .IfNone([])
            + Query.Map(static query => (View)new TextField(query) { Key = new Key.Named("Search").Under(query.Key), Form = ControlForm.Search, Clears = true }).ToSeq()) switch {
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
