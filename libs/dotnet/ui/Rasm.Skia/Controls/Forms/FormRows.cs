using System.Globalization;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Parts;
using Rasm.Skia.Plotting;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Controls.Forms;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class ValidationPlacement {
    public static readonly ValidationPlacement Inline = new();
    public static readonly ValidationPlacement Note = new();
}

public sealed record FieldRow(string Label, View Control) : View.Component {
    public Option<string> Help { get; init; }
    public Option<Error> Refused { get; init; }
    public ValidationPlacement Validation { get; init; } = ValidationPlacement.Note;
    public TypeRole LabelRole { get; init; } = TypeRole.Label;
    public bool Wide { get; init; }
    public Seq<View> Tools { get; init; }
    public Option<Key> SharedColumns { get; init; }
    public Search Highlight { get; init; } = Search.Everything;
    public bool Quiet { get; init; }

    // --- [DRAWING]

    public override View Drawn(Context context) {
        Tracks columns = Columns(context, SharedColumns, None);
        return Laid(Rows(columns, context.Format.Culture), columns);
    }

    internal Seq<Seq<View>> Rows(Tracks columns, CultureInfo culture) {
        Key key = (Key || Control.Key).IfNone(() => new Key.Named(Label));
        Option<Text> refusal = Refused.Map(error => Form.Refusal(key, error));
        bool inline = !Wide && Validation == ValidationPlacement.Inline && refusal.IsSome;
        View caption = Quieted(refusal.Filter(_ => inline).IfNone(() => new Text(Highlight.Marked(Label, culture)) { Key = key.Caption() }) with {
            Role = LabelRole,
            MaxLines = 1,
            Behavior = Behavior.None with { Help = CommandAppearance.HelpTip(Help) },
        });
        View held = Quieted(Refused.Fold(Control, static (view, _) => view.WithState(StyleState.Refused)) with {
            Spoken = Control.Spoken with {
                Label = Control.Spoken.Label || Some(Label),
                Help = Control.Spoken.Help || Help,
                LabelledBy = Wide || inline ? Control.Spoken.LabelledBy : caption.Key,
                Validation = Accessible.Merge(Control.Spoken.Validation, Refused.Map(static error => new AccessValidation(Invalid: true) { Message = error.Message })),
                Relations = Accessible.Merge(refusal.Map(static note => new AccessRelations { ErrorMessage = note.Key }), Control.Spoken.Relations),
            },
        });
        Seq<View> line = (Tools.IsEmpty, Wide) switch {
            (true, true) => [Spanned(held, columns)],
            (true, false) => [caption, held],
            (false, _) => [Spanned(new Flex(PhysicalAxis.Horizontal,
                Seq(Wide ? held.Stretched(PhysicalAxis.Horizontal) : new Grid(columns, Seq(caption, held)).Stretched(PhysicalAxis.Horizontal)) + Tools) {
                Key = new Key.Named(nameof(StyleRole.FieldRow)).Under(key),
                Style = new(StyleRole.FieldRow),
                Align = UnitPoint.Center,
            }, columns)],
        };
        return line.Cons(refusal.Filter(_ => !inline).Map(note => Seq(Spanned(note, columns))).ToSeq());

        View Quieted(View view) => Quiet ? view.WithState(StyleState.Muted) : view;
    }

    internal static Tracks Columns(Context context, Option<Key> shared, Option<float> sized)
        => new(sized.Match(Some: static width => new Sizing.Fixed(new Metric.Points(width)), None: () => Sizing.Content with {
            Limits = new Limits(None, Metric.Points.Validated(Rest(context)).ToOption().Filter(static width => width.Value > 0f).Map(static Metric (width) => width)),
        }), Sizing.Fill) { Shared = shared };

    internal static float Rest(Context context) => context.Width * (float)context.Theme.Theme.Metrics.Label;

    internal static Option<Axis> Reach(Context context) {
        (float near, float far) = (context.Theme.Control, context.Width - context.Theme.Control);
        return far > near
            ? (context.Format.Culture.TextInfo.IsRightToLeft ? AxisRange.Validated(far, near) : AxisRange.Validated(near, far)).ToOption().Map<Axis>(static range => new Axis.Linear(range))
            : None;
    }

    internal static View Spanned(View view, Tracks columns) => view with { BoxSizing = view.BoxSizing with { Span = new CellSpan(columns.Sizes.Count, 1) } };

    internal static bool UsesFullWidth(Option<ControlForm> form, Option<Arrangement> arrangement)
        => form == Some(ControlForm.Scrub) || arrangement.Exists(static layout => layout is Arrangement.List or Arrangement.Frames or Arrangement.Gallery or Arrangement.Sheets);

    internal static View Laid(Seq<Seq<View>> rows, Tracks columns) {
        Seq<Seq<View>> cells = rows.Strict();
        View grid = new Grid(columns, cells).Stretched(PhysicalAxis.Horizontal);
        return cells.ForAll(static row => row.Count is 1) ? grid : new Fitted(grid,
            new Flex(PhysicalAxis.Vertical, cells.Flatten().Map(static cell => cell with { BoxSizing = cell.BoxSizing with { Span = None } })) { Gap = Gap.Row });
    }
}

public sealed record Heading(Option<string> Title) : View.Component {
    public Option<string> Summary { get; init; }
    public Option<string> Help { get; init; }
    public TypeRole Role { get; init; } = TypeRole.Title;
    public Option<int> MaxLines { get; init; } = 1;
    public Search Highlight { get; init; } = Search.Everything;
    public Seq<View> Actions { get; init; }
    internal Func<View, View> Titled { get; init; } = identity;

    // --- [DRAWING]

    public override View Drawn(Context context) {
        Seq<View> text = Title.Map<View>(title => new Text(Highlight.Marked(title, context.Format.Culture)) {
            Role = Role,
            MaxLines = MaxLines,
            Behavior = Behavior.None with { Help = CommandAppearance.HelpTip(Help) },
            Spoken = Accessible.Derived with { Role = AccessRole.Heading, Label = title, Help = Help },
        }).ToSeq() + Summary.Map<View>(static summary => new Text(summary) { Role = TypeRole.Note, MaxLines = 1 }).ToSeq();
        Seq<View> head = text switch {
            [] => [],
            [var only] => [Titled(only).Stretched(PhysicalAxis.Horizontal)],
            _ => [Titled(new Flex(PhysicalAxis.Vertical, text) { Gap = Gap.Inner }).Stretched(PhysicalAxis.Horizontal)],
        };
        return new Flex(PhysicalAxis.Horizontal, head + Actions) {
            Align = UnitPoint.Center,
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
        };
    }
}

public sealed record Section(Heading Header, Func<View> Body) : View.Component {
    public bool Divided { get; init; }
    public Option<Bound<bool>> Open { get; init; }
    public bool Changed { get; init; }
    public Gap Gap { get; init; } = Gap.Row;

    // --- [DRAWING]

    public override View Drawn(Context context) {
        bool open = Open.ForAll(static bound => bound.Value.IfNone(noneValue: false));
        Key key = (Key || Open.Map(static bound => bound.Key) || Header.Key || Header.Title.Map(static Key (name) => new Key.Named(name))).IfNone(Editing.Key.Slot.Handle);
        Key bodyKey = new Key.Named(nameof(Body)).Under(key);
        Option<Func<Seq<View>, View>> trigger = Open.Map<Func<Seq<View>, View>>(bound => face => {
            Option<string> help = bound.Refused.Map(static error => error.Message) || Header.Help || bound.Help;
            View chevron = new Layers { Style = new(StyleRole.Chevron) { States = DisclosureState.Marks(open, bound.Settable).Union(Changed ? [StyleState.Changed] : []) } };
            return new Flex(PhysicalAxis.Horizontal, face.Add(chevron)) {
                Align = UnitPoint.Center,
                Key = new Key.Named(nameof(Open)).Under(key),
                Behavior = Behavior.None with {
                    Part = bound.Settable ? Some<Part>(new Part.Press(_ => bound.Write(EditPhase.Commit, !open))) : None,
                    Help = CommandAppearance.HelpTip(help),
                },
                Spoken = Accessible.Derived with {
                    Role = AccessRole.Disclosure,
                    Label = Header.Title || Some(bound.Name),
                    Help = help,
                    Expanded = open,
                    Relations = open ? Some(new AccessRelations { Controls = bodyKey }) : None,
                },
            };
        });
        bool headed = Header.Title.IsSome || Header.Summary.IsSome;
        Heading heading = trigger.Fold(Header, (held, draw) => headed
            ? held with { Titled = face => draw([face.Stretched(PhysicalAxis.Horizontal)]) }
            : held with { Actions = held.Actions.Add(draw([])) });
        return new Flex(PhysicalAxis.Vertical, [
            .. Divided ? Seq(Divider(PhysicalAxis.Vertical)) : [],
            .. headed || !heading.Actions.IsEmpty ? Seq<View>(heading) : [],
            .. open ? Seq(Open.IsSome ? new Layers(Body()) { Key = bodyKey }.Stretched(PhysicalAxis.Horizontal) : Body()) : [],
        ]) {
            Key = Key.IsNone ? Some(key) : None,
            Gap = Gap,
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            Spoken = Accessible.Derived with { Role = AccessRole.Group, Label = Header.Title, Help = Header.Help, Expanded = Open.Map(_ => open) },
        };
    }
}
