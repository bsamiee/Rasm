using System.Diagnostics.Tracing;
using System.Globalization;
using NodaTime;
using NodaTime.Text;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;
using Rasm.Skia.Text;
using SuperLinq;

namespace Rasm.Skia.Controls.Collections;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record LogEntry(Key Key, Instant At, EventLevel Level, string Message) {
    public Option<string> Source { get; init; }
    public Map<string, string> Fields { get; init; }
}

file sealed record LogContents(Option<HashSet<EventLevel>> Levels, bool Grouped, Seq<LogEntry> Entries) {
    internal static (Seq<(LogEntry Entry, int Count)> Runs, Seq<(EventLevel Level, int Count)> Counts) Read(LogContents contents) {
        Seq<LogEntry> found = contents.Entries.Filter(entry => contents.Levels.ForAll(shown => shown.Contains(entry.Level))).Strict();
        return ((contents.Grouped
                ? toSeq(found.AsEnumerable().GroupAdjacent(static entry => (entry.Level, entry.Source, entry.Message, entry.Fields))
                    .Select(static run => (Entry: run.First(), Count: run.Count())))
                : found.Map(static entry => (Entry: entry, Count: 1))).Strict(),
            toSeq(contents.Entries.CountBy(static entry => entry.Level).OrderBy(static level => level.Key).Select(static level => (level.Key, level.Value))).Strict());
    }
}

public sealed record Log(Seq<LogEntry> Entries) : View.Component {
    public Option<Bound<HashSet<EventLevel>>> Levels { get; init; }
    public Search Find { get; init; } = Search.Everything;
    public Option<Bound<string>> Query { get; init; }
    public Option<Bound<Selection>> Chosen { get; init; }
    public Option<LocalTimePattern> Stamp { get; init; }
    public DateTimeZone Zone { get; init; } = DateTimeZone.Utc;
    public bool Grouped { get; init; } = true;
    public bool Wrap { get; init; }
    public bool Follows { get; init; } = true;

    public override View Build(BuildContext context) {
        CultureInfo culture = context.Format.Culture;
        Search asked = Find.With(Query);
        Option<LocalTimePattern> stamp = Stamp.Map(pattern => pattern.WithCulture(culture));
        (Seq<(LogEntry Entry, int Count)> runs, Seq<(EventLevel Level, int Count)> counts)
            = context.Remembered(new LogContents(Levels.Bind(static levels => levels.Value), Grouped, Entries), LogContents.Read);
        Option<LineGeometry> measure = Wrap ? Some(LineGeometry.Measure(context, TypeRole.Body, padding: context.Theme.Points(Gap.Row))) : None;
        View listed = new CollectionView<(LogEntry Entry, int Count)>(Bound.ReadOnly(Key.IfNone(static () => new Key.Named(nameof(Log))), Readout.Words.Write(culture, nameof(Log)), runs),
            run => new Item<(LogEntry Entry, int Count)>(run.Entry.Message).Styled(presentation: Some<Func<(View Caption, Option<View> Picture, Option<View> Toggle, Option<View> Value), View>>(
                _ => Line(culture, asked, stamp, run))),
            static run => run.Entry.Key) {
            Arrangement = new Arrangement.List { Height = Sizing.Fill },
            Find = Find,
            Query = Query,
            Chosen = Chosen,
            Follows = Follows,
            Indexed = Some<Func<(LogEntry Entry, int Count), IndexEntry>>(static run => new IndexEntry(
                run.Entry.Message.Cons(run.Entry.Source.ToSeq()) + run.Entry.Fields.ToSeq().Bind(static field => Seq(field.Key, field.Value)))),
            Lifted = Some<Func<Seq<Seq<(LogEntry Entry, int Count)>>, DataTransfer>>(moving => string.Join('\n', moving.Flatten().Map(run => string.Join(' ',
                Stamped(stamp, run.Entry).ToSeq() + run.Entry.Source.ToSeq() + Seq(run.Entry.Message)
                + run.Entry.Fields.ToSeq().Map(static field => $"{field.Key}={field.Value}"))))),
            Estimate = measure.Map<Func<(LogEntry Entry, int Count), float>>(static geometry => run =>
                run.Entry.Message.Split('\n').Sum(line => geometry.Height(line.Length) - geometry.Padding) + geometry.Padding),
        }.Grown();
        return Levels.Map<View>(levels => new Flex(PhysicalAxis.Vertical, Bar(levels, counts, culture), listed).Grown()).IfNone(listed);
    }

    private Option<string> Stamped(Option<LocalTimePattern> stamp, LogEntry entry) => stamp.Map(pattern => pattern.Format(entry.At.InZone(Zone).TimeOfDay));

    private Flex Line(CultureInfo culture, Search asked, Option<LocalTimePattern> stamp, (LogEntry Entry, int Count) run) {
        HashSet<StyleState> signal = Signal(run.Entry.Level);
        return new(PhysicalAxis.Horizontal,
            Stamped(stamp, run.Entry).Map(static text => (View)new Text(text) { Role = TypeRole.Code }).ToSeq()
            + Seq<View>(new Layers { Style = new(StyleRole.Status) { States = signal, Opacity = signal.IsEmpty ? Fraction.MinValue : Fraction.MaxValue } })
            + run.Entry.Source.Map(source => (View)new Text(asked.Marked(source, culture)) { Role = TypeRole.Note, MaxLines = 1 }).ToSeq()
            + Seq(new Text(asked.Marked(run.Entry.Message, culture)) { MaxLines = Wrap ? None : Some(1) }.Stretched(PhysicalAxis.Horizontal))
            + run.Entry.Fields.ToSeq().Map(field => (View)new Flex(PhysicalAxis.Horizontal,
                new Text(asked.Marked(field.Key, culture)) { Role = TypeRole.Note },
                new Text(asked.Marked(field.Value, culture)) { Role = TypeRole.Code }) { Style = StyleRole.Chip })
            + (run.Count > 1 ? Seq(CommandAppearance.Badge(culture.Figure(run.Count)) with {
                Accessibility = new() { Label = Readout.Words.Write(culture, "Log.Repeated", ("count", run.Count)) },
            }) : [])) {
            Style = ElementStyle.None with { States = signal },
            Width = Sizing.Fill,
        };
    }

    private static Flex Bar(Bound<HashSet<EventLevel>> levels, Seq<(EventLevel Level, int Count)> counts, CultureInfo culture)
        => new(PhysicalAxis.Horizontal, counts.Map<View>(group => {
            string name = group.Level.ToString();
            string label = Readout.Words.Write(culture, name);
            Bound<bool> shown = (levels with { Value = levels.Value.IfNone(() => toHashSet(counts.Map(static entry => entry.Level))) }).Focused<bool>(
                enabled => enabled.Contains(group.Level), (enabled, on) => on ? enabled.TryAdd(group.Level) : enabled.Remove(group.Level)) with {
                Key = new Key.Named(name).Under(levels.Key),
                Name = Readout.Words.Write(culture, "Log.LevelCount", ("level", label), ("count", group.Count)),
            };
            return new Toggle(shown) {
                Key = shown.Key,
                Kind = ControlKind.Button,
                Content = [new Layers { Style = new(StyleRole.Status) { States = Signal(group.Level) } }, new Text(label),
                    new Text(culture.Figure(group.Count)) { Role = TypeRole.Note }],
            };
        })) {
            Style = StyleRole.Toolbar,
            Width = Sizing.Fill,
            Accessibility = new() { Role = AccessibilityRole.Toolbar },
        };

    private static HashSet<StyleState> Signal(EventLevel level)
        => level switch {
            EventLevel.Critical or EventLevel.Error => [StyleState.Refused],
            EventLevel.Warning => [StyleState.Warning],
            EventLevel.LogAlways or EventLevel.Informational or EventLevel.Verbose => [],
        };
}
