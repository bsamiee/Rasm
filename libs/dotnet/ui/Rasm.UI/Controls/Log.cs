using System.Diagnostics.Tracing;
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

    private Search Found => Query.Bind(static query => query.Value).Map(Search.Of).IfNone(Search.Everything);

    // --- [DRAWING]

    public override View Drawn(Context context) => Listed(context, Runs(context));

    private View Listed(Context context, Seq<(LogEntry Entry, int Count)> runs)
        => new View.Stack(PhysicalAxis.Vertical,
            Bar(context).ToSeq().Add(new View.Scroll(PhysicalAxis.Vertical, Rows(context, runs, toHashMap(runs.Map(static run => (run.Entry.Key, run))))) {
                Rules = new ScrollRules { KeepsEnd = Follows },
            }.Grown)).Grown;

    private View Rows(Context context, Seq<(LogEntry Entry, int Count)> runs, HashMap<Key, (LogEntry Entry, int Count)> keyed)
        => Chosen.Map(chosen => (View)new Part.Choose(runs.Map(static run => run.Entry.Key), chosen).Listed(PhysicalAxis.Vertical, key => Line(context, keyed[key])))
            .IfNone(() => new View.List(PhysicalAxis.Vertical, runs.Map(static run => run.Entry.Key), key => Line(context, keyed[key]))) with {
            Behavior = Behavior.None with { Lift = Lift.Text(key => keyed.Find(key).Map(run => string.Join(' ', Stamped(context, run.Entry).ToSeq() + run.Entry.Source.ToSeq() + Seq(run.Entry.Message)))) },
            Spoken = Accessible.Derived with { Role = AccessRole.List },
        };

    private Seq<(LogEntry Entry, int Count)> Runs(Context context)
        => Entries.Filter(entry => Levels.Bind(static levels => levels.Value).ForAll(shown => shown.Contains(entry.Level))
                && (Found.Matches(entry.Message, context.Format.Culture) || entry.Source.Exists(source => Found.Matches(source, context.Format.Culture)))) switch {
                    var kept when Grouped => toSeq(kept.AsEnumerable().GroupAdjacent(static entry => (entry.Level, entry.Source, entry.Message)).Select(static run => (Entry: run.First(), Count: run.Count()))),
                    var kept => kept.Map(static entry => (Entry: entry, Count: 1)),
                };

    private Option<string> Stamped(Context context, LogEntry entry) => Stamp.Map(pattern => pattern.WithCulture(context.Format.Culture).Format(entry.At.InZone(Zone).TimeOfDay));

    private View Line(Context context, (LogEntry Entry, int Count) run)
        => new View.Stack(PhysicalAxis.Horizontal,
            Stamped(context, run.Entry).Map(static text => (View)new View.Text(text) { Role = TypeRole.Code }).ToSeq()
            + Seq<View>(new View.Layers { Style = new(StyleRole.Status) { States = Signal(run.Entry.Level), Opacity = Signal(run.Entry.Level).IsEmpty ? Fraction.MinValue : Fraction.MaxValue } })
            + run.Entry.Source.Map(source => (View)new View.Text(Found.Marked(source, context.Format.Culture)) { Role = TypeRole.Note, Layout = new TextLayout { MaxLines = 1 } }).ToSeq()
            + Seq<View>(new View.Text(Found.Marked(run.Entry.Message, context.Format.Culture)) { Layout = new TextLayout { MaxLines = Wrap ? None : Some(1) } }.Stretched(PhysicalAxis.Horizontal))
            + run.Entry.Fields.ToSeq().Map(static field => (View)new View.Stack(PhysicalAxis.Horizontal, new View.Text(field.Key) { Role = TypeRole.Note }, new View.Text(field.Value) { Role = TypeRole.Code }) { Style = new(StyleRole.Chip) })
            + (run.Count > 1 ? Seq<View>(new View.Text(run.Count.ToString(context.Format.Culture)) { Style = new(StyleRole.Badge) }) : [])) {
            Style = Style.None with { States = Signal(run.Entry.Level) },
            Sizing = BoxSizing.Content with { Width = Sizing.Fill },
        };

    private Option<View> Bar(Context context)
        => (Levels.Map(levels => Level(context, levels)).IfNone([]) + Query.Map(static query => (View)new TextField(query) { Form = ControlForm.Search }).ToSeq()) switch {
            { IsEmpty: true } => None,
            var bar => Some<View>(new View.Stack(PhysicalAxis.Horizontal, bar) {
                Style = new(StyleRole.Toolbar),
                Sizing = BoxSizing.Content with { Width = Sizing.Fill },
                Spoken = Accessible.Derived with { Role = AccessRole.Toolbar },
            }),
        };

    private Seq<View> Level(Context context, Bound<HashSet<EventLevel>> levels)
        => toSeq(Entries.CountBy(static entry => entry.Level).OrderBy(static group => group.Key)).Map(group => (View)new Toggle(new Bound<bool>(
            new Key.Named(group.Key.ToString()), group.Key.ToString(), levels.Value.Map(shown => shown.Contains(group.Key)), edit => levels.Edited(edit.In<HashSet<EventLevel>>(
                shown => Some(shown.Contains(group.Key)),
                (shown, on) => on ? shown.TryAdd(group.Key) : shown.Remove(group.Key)))) {
            Settable = levels.Settable,
        }) {
            Form = ControlForm.Button,
            Content = [
                new View.Layers { Style = new(StyleRole.Status) { States = Signal(group.Key) } },
                new View.Text(Messages.Of(typeof(View).Assembly).Write(context.Format.Culture, group.Key.ToString())),
                new View.Text(group.Value.ToString(context.Format.Culture)) { Role = TypeRole.Note },
            ],
        });

    private static HashSet<StyleState> Signal(EventLevel level)
        => level switch {
            EventLevel.Critical or EventLevel.Error => [StyleState.Refused],
            EventLevel.Warning => [StyleState.Warning],
            _ => [],
        };
}
