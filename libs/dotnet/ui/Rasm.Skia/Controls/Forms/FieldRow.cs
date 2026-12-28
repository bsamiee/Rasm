using System.ComponentModel;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Figures;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Controls.Forms;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class ValidationPlacement {
    [Description("In place of the label")]
    public static readonly ValidationPlacement Inline = new();

    [Description("On a line of its own below the control")]
    public static readonly ValidationPlacement Note = new();
}

[SmartEnum]
public sealed partial class LabelPlacement {
    [Description("In the column the labels of a form share")]
    public static readonly LabelPlacement Beside = new();

    [Description("On a line of its own, with the tools of the row at its end")]
    public static readonly LabelPlacement Above = new();

    [Description("Left to the control, which takes the whole width")]
    public static readonly LabelPlacement Within = new();

    internal static LabelPlacement Of(Option<ControlKind> kind, Option<Arrangement> arrangement)
        => kind == Some(ControlKind.Scrub) || arrangement.Exists(static layout => layout is Arrangement.List or Arrangement.Frames or Arrangement.Gallery or Arrangement.Sheets)
            ? Within : Beside;
}

public sealed record FieldRow(string Label, View Control) : View.Component {
    public Option<string> Help { get; init; }
    public Option<Error> Refused { get; init; }
    public ValidationPlacement Validation { get; init; } = ValidationPlacement.Note;
    public LabelPlacement Placement { get; init; } = LabelPlacement.Beside;
    public TypeRole LabelRole { get; init; } = TypeRole.Label;
    [Description("What stands at the end of the row, as a button that opens more of the field")]
    public Seq<View> Tools { get; init; }
    public Option<Key> SharedColumns { get; init; }
    public Search Highlight { get; init; } = Search.Everything;
    [Description("Set back while a person changes another row")]
    public bool Quiet { get; init; }

    private Key Subject => (Key || Control.Key).IfNone(() => new Key.Named(Label));

    internal Option<Text> Refusal => Refused.Map(error => Form.Refusal(Subject, error));

    [Description("The control and its tools without a label to be seen, as a sentence or a strip of frames shows them")]
    internal View Inline => Tools.IsEmpty ? Shown(Control, None) : Tooled(Shown(Control, None));

    public override View Drawn(Context context) {
        Tracks columns = Columns(context, SharedColumns, None);
        return Laid(Rows(columns, context), columns);
    }

    internal Seq<Seq<View>> Rows(Tracks columns, Context context) {
        Option<Slider> named = Control is Slider slider && slider.ShowsName(context) ? Some(slider) : None;
        bool within = named.IsSome || Placement == LabelPlacement.Within;
        bool replaced = !within && Validation == ValidationPlacement.Inline && Refused.IsSome;
        View label = Quieted(Refusal.Filter(_ => replaced).IfNone(() => new Text(Highlight.Marked(Label, context.Format.Culture)) { Key = Subject.Caption() }) with {
            Role = LabelRole,
            MaxLines = 1,
            Behavior = Behavior.None with { Help = CommandAppearance.HelpTip(Help) },
        });
        View control = Shown(named.Map<View>(slider => slider with { Label = slider.Label || Some(label) }).IfNone(Control), label.Key.Filter(_ => !within && !replaced));
        Seq<Seq<View>> lines = (within, Placement == LabelPlacement.Above, Tools.IsEmpty) switch {
            (true, _, true) => [[Spanned(control, columns)]],
            (true, _, false) => [[Spanned(Tooled(control), columns)]],
            (false, true, true) => [[Spanned(label, columns)], [Spanned(control, columns)]],
            (false, true, false) => [[Spanned(Tooled(label), columns)], [Spanned(control, columns)]],
            (false, false, true) => [[label, control]],
            (false, false, false) => [[Spanned(Tooled(new Grid(columns, Seq(label, control))), columns)]],
        };
        return lines + Refusal.Filter(_ => !replaced && named.IsNone).Map(note => Seq(Spanned(note, columns))).ToSeq();
    }

    private View Quieted(View view) => Quiet ? view.WithState(StyleState.Muted) : view;

    private View Shown(View control, Option<Key> label)
        => Quieted(Refused.Fold(control, static (view, _) => view.WithState(StyleState.Refused)) with {
            Spoken = Control.Spoken with {
                Label = Control.Spoken.Label || Some(Label),
                Help = Control.Spoken.Help || Help,
                LabelledBy = label || Control.Spoken.LabelledBy,
                Validation = Accessible.Merge(Control.Spoken.Validation, Accessible.Refused(Refused).Validation),
                Relations = Accessible.Merge(Refusal.Map(static note => new AccessRelations { ErrorMessage = note.Key }), Control.Spoken.Relations),
            },
            StaysWhileHeld = true,
        });

    private Flex Tooled(View lead)
        => new(PhysicalAxis.Horizontal, lead.Stretched(PhysicalAxis.Horizontal).Cons(Tools)) {
            Key = new Key.Named(nameof(StyleRole.FieldRow)).Under(Subject),
            Style = StyleRole.FieldRow,
            Align = UnitPoint.Center,
        };

    // --- [COLUMNS]

    internal static Tracks Columns(Context context, Option<Key> shared, Option<float> sized)
        => new(sized.Match(Some: static width => new Sizing.Fixed(new StyleLength(width)), None: () => Sizing.Content with {
            Limits = new Limits(None, StyleLength.Validated(Rest(context)).ToOption().Filter(static width => width.Points > 0f)),
        }), Sizing.Fill) { Shared = shared };

    internal static float Rest(Context context) => context.Width * (float)context.Theme.Theme.Metrics.Label;

    internal static Option<Axis> Reach(Context context) {
        (float near, float far) = (context.Theme.Control, context.Width - context.Theme.Control);
        return far > near
            ? (context.RightToLeft ? AxisRange.Validated(far, near) : AxisRange.Validated(near, far)).ToOption().Map<Axis>(static range => new Axis.Linear(range))
            : None;
    }

    internal static View Spanned(View view, Tracks columns) => view with { BoxSizing = view.BoxSizing with { Span = new CellSpan(columns.Sizes.Count, 1) } };

    internal static View Laid(Seq<Seq<View>> rows, Tracks columns) {
        Seq<Seq<View>> cells = rows.Strict();
        View grid = new Grid(columns, cells).Stretched(PhysicalAxis.Horizontal);
        return cells.ForAll(static row => row.Count is 1) ? grid : new Fitted(grid,
            new Flex(PhysicalAxis.Vertical, cells.Flatten().Map(static cell => cell with { BoxSizing = cell.BoxSizing with { Span = None } })) { Gap = Gap.Row });
    }
}
