using System.Globalization;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Plotting;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Controls.Forms;

// --- [TYPES] ---------------------------------------------------------------------------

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
                Validation = Accessible.Merge(Control.Spoken.Validation, Reading.Refused(Refused).Validation),
                Relations = Accessible.Merge(refusal.Map(static note => new AccessRelations { ErrorMessage = note.Key }), Control.Spoken.Relations),
            },
            StaysWhileHeld = true,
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
