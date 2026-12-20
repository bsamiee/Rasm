using System.Diagnostics.Tracing;
using System.Globalization;
using BitFaster.Caching.Lru;
using NodaTime;
using NodaTime.Text;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.SourceCode;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Parts;
using Rasm.Skia.Styling;
using SuperLinq;

namespace Rasm.Skia.Controls.Collections;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record LogEntry(Key Key, Instant At, EventLevel Level, string Message) {
    public Option<string> Source { get; init; }
    public Map<string, string> Fields { get; init; }
}

file sealed record LogProjection(
    HashMap<Key, (LogEntry Entry, int Count)> ByKey,
    Seq<Key> Keys,
    Seq<(EventLevel Level, int Count)> Counts) {
    private static readonly FastConcurrentLru<(Seq<LogEntry> Entries, Option<HashSet<EventLevel>> Levels, Search Find, bool Grouped, CultureInfo Culture), LogProjection> s_cache = new(capacity: 32);

    internal static LogProjection Build(Seq<LogEntry> entries, Option<HashSet<EventLevel>> levels, Search found, bool grouped, CultureInfo culture)
        => s_cache.GetOrAdd((entries, levels, found, grouped, culture), static request => {
            Seq<(EventLevel Level, int Count)> counts = toSeq(request.Entries.CountBy(static entry => entry.Level).OrderBy(static group => group.Key)
                .Select(static group => (group.Key, group.Value))).Strict();
            Seq<LogEntry> filtered = request.Entries.Filter(entry => request.Levels.ForAll(shown => shown.Contains(entry.Level))
                && (request.Find.Terms.IsEmpty || request.Find.Matches(entry.Message, request.Culture)
                    || entry.Source.Exists(source => request.Find.Matches(source, request.Culture))
                    || entry.Fields.ToSeq().Exists(field => request.Find.Matches(field.Key, request.Culture) || request.Find.Matches(field.Value, request.Culture)))).Strict();
            Seq<(LogEntry Entry, int Count)> runs = toSeq((request.Grouped
                ? toSeq(filtered.AsEnumerable().GroupAdjacent(static entry => (entry.Level, entry.Source, entry.Message, entry.Fields))
                    .Select(static run => (Entry: run.First(), Count: run.Count())))
                : filtered.Map(static entry => (Entry: entry, Count: 1))).DistinctBy(static run => run.Entry.Key)).Strict();
            return new(Keyed.Index(runs.Map(static run => (run.Entry.Key, run))), runs.Map(static run => run.Entry.Key).Strict(), counts);
        });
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
        Option<LineGeometry> measure = Wrap ? Some(LineGeometry.Measure(context, TypeRole.Body, padding: context.Theme.Points(Gap.Row))) : None;
        Lift text = Lift.Text(key => projection.ByKey.Find(key).Map(held => string.Join(' ',
            Stamped(stamp, held.Entry).ToSeq() + held.Entry.Source.ToSeq() + Seq(held.Entry.Message)
            + held.Entry.Fields.ToSeq().Map(static field => $"{field.Key}={field.Value}"))));
        Part.Choose choose = new(projection.Keys, Chosen) { Lifted = text.Payload };
        List listed = choose.Listed(PhysicalAxis.Vertical, key =>
            projection.ByKey.Find(key).Map(run => (View)Line(culture, found, stamp, run)).IfNone(static () => new Layers())) with {
            VariableExtent = Wrap,
            Estimate = measure.Map<Func<Key, float>>(geometry => key => projection.ByKey.Find(key)
                .Map(run => run.Entry.Message.Split('\n').Sum(line => geometry.Height(line.Length) - geometry.Padding) + geometry.Padding)
                .IfNone(geometry.LineHeight + geometry.Padding)),
            Anchor = Selection.Of(Chosen).Lead,
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            Spoken = Accessible.Derived with { Role = AccessRole.List },
        };
        return new Flex(PhysicalAxis.Vertical,
            Bar(culture, projection.Counts).ToSeq().Add(new Scroll(PhysicalAxis.Vertical, listed) {
                KeepsEnd = Follows,
            }.Grown())).Grown();
    }

    private Option<string> Stamped(Option<LocalTimePattern> stamp, LogEntry entry) => stamp.Map(pattern => pattern.Format(entry.At.InZone(Zone).TimeOfDay));

    private Flex Line(CultureInfo culture, Search found, Option<LocalTimePattern> stamp, (LogEntry Entry, int Count) run) {
        HashSet<StyleState> signal = Signal(run.Entry.Level);
        return new(PhysicalAxis.Horizontal,
            Stamped(stamp, run.Entry).Map(static text => (View)new Text(text) { Role = TypeRole.Code }).ToSeq()
            + Seq<View>(new Layers { Style = new(StyleRole.Status) { States = signal, Opacity = signal.IsEmpty ? Fraction.MinValue : Fraction.MaxValue } })
            + run.Entry.Source.Map(source => (View)new Text(found.Marked(source, culture)) { Role = TypeRole.Note, MaxLines = 1 }).ToSeq()
            + Seq(new Text(found.Marked(run.Entry.Message, culture)) { MaxLines = Wrap ? None : Some(1) }.Stretched(PhysicalAxis.Horizontal))
            + run.Entry.Fields.ToSeq().Map(field => (View)new Flex(PhysicalAxis.Horizontal,
                new Text(found.Marked(field.Key, culture)) { Role = TypeRole.Note },
                new Text(found.Marked(field.Value, culture)) { Role = TypeRole.Code }) { Style = new(StyleRole.Chip) })
            + (run.Count > 1 ? Seq<View>(new Text(run.Count.ToString(culture)) {
                Style = new(StyleRole.Badge),
                VerticalAlignment = Fraction.Half,
                Spoken = Accessible.Derived with { Label = Messages.Of(typeof(View).Assembly).Write(culture, "Log.Repeated", ("count", run.Count)) },
            }) : [])) {
            Style = Look.None with { States = signal },
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            Spoken = Accessible.Derived with { Role = AccessRole.ListItem, Label = run.Entry.Message },
        };
    }

    private Option<View> Bar(CultureInfo culture, Seq<(EventLevel Level, int Count)> counts) {
        Messages messages = Messages.Of(typeof(View).Assembly);
        Seq<View> entries = Levels.Map(levels => counts.Map(group => {
            EventLevel level = group.Level;
            string name = level.ToString();
            string label = messages.Write(culture, name);
            Bound<bool> shown = (levels with { Value = levels.Value.IfNone(() => toHashSet(counts.Map(static entry => entry.Level))) }).Focused<bool>(
                enabled => enabled.Contains(level), (enabled, on) => on ? enabled.TryAdd(level) : enabled.Remove(level)) with {
                Key = new Key.Named(name).Under(levels.Key),
                Name = messages.Write(culture, "Log.LevelCount", ("level", label), ("count", group.Count)),
            };
            return (View)new Toggle(shown) {
                Key = shown.Key,
                Form = ControlForm.Button,
                Content = [new Layers { Style = new(StyleRole.Status) { States = Signal(level) } }, new Text(label),
                    new Text(group.Count.ToString(culture)) { Role = TypeRole.Note }],
            };
        })).IfNone([]) + Query.Map(static query => (View)new TextField(query) { Key = Editing.Key.Slot.Search.Under(query.Key), Form = ControlForm.Search, Clears = true }).ToSeq();
        return entries.IsEmpty ? None : Some<View>(new Flex(PhysicalAxis.Horizontal, entries) {
            Style = new(StyleRole.Toolbar),
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            Spoken = Accessible.Derived with { Role = AccessRole.Toolbar },
        });
    }

    private static HashSet<StyleState> Signal(EventLevel level)
        => level switch {
            EventLevel.Critical or EventLevel.Error => [StyleState.Refused],
            EventLevel.Warning => [StyleState.Warning],
            EventLevel.LogAlways or EventLevel.Informational or EventLevel.Verbose => [],
        };
}
